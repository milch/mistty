import Darwin
import Foundation
import os

package enum Startup: String, Error, LocalizedError {
    case savedStopUnavailable, approval
    case ready, requestImport, racing, recovery, refused, unavailable, timedOut, invalid, direct, wrongVariant

    package var errorDescription: String? {
        switch self {
        case .approval: "Allow Mistty to run in the background in System Settings > General > Login Items, then try again."
        case .savedStopUnavailable:
            "This daemon cannot save the workspace on stop. Use Cmd+Q to keep jobs running, or daemon stop --yes --discard to end them and discard the workspace."
        case .recovery: "A saved workspace is available. Use daemon start --restore or --fresh."
        case .refused: "Cannot safely read the daemon checkpoint. Check its format and permissions."
        case .direct:
            "Another listener may own \(DaemonPaths.server.cli). Quit any older app and check daemon status. " +
            "Only remove a stale socket after verifying no app or daemon owns it. Leave the lock and checkpoint in place."
        case .wrongVariant: "Use the mistty-cli bundled with the target app to start its daemon."
        case .timedOut: "Timed out waiting for the daemon. Check daemon status before trying again."
        case .invalid: "Invalid daemon startup response."
        case .racing: "Another owner holds the socket lock."
        case .unavailable: "Daemon unavailable. Check the bundled helper and socket permissions."
        case .requestImport, .ready: nil
        }
    }

    package static let fd: Int32 = 3

    package func send(fd: Int32) {
        UnixSocket.sendFrame(fd: fd, payload: Data(rawValue.utf8))
    }

    package static func configure(_ fd: Int32) throws {
        var on: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw Startup.unavailable }
    }

    package static func receiveImport(fd: Int32) throws -> WorkspaceSnapshot? {
        requestImport.send(fd: fd)
        guard let data = UnixSocket.receiveFrame(fd: fd, maxSize: Int(MisttyIPC.maxMessageSize), deadline: .now() + 10)
        else { throw Startup.invalid }
        return try JSONDecoder().decode(WorkspaceSnapshot?.self, from: data)
    }
}

package struct DaemonLauncher: Sendable {
    private let paths: DaemonPaths
    private let helper: URL
    private let fixtureRoot: String?
    private let role: Hello.Role
    private let importAppKit: @Sendable () throws -> Data?
    private let connection = OSAllocatedUnfairLock<FileHandle?>(initialState: nil)

    package init(role: Hello.Role = .probe, importAppKit: @escaping @Sendable () throws -> Data? = { nil }) {
        paths = role == .gui ? .server : .client
        helper = DaemonMode.executable.deletingLastPathComponent().appendingPathComponent("misttyd")
        fixtureRoot = DaemonMode.fixtureRoot
        self.role = role
        self.importAppKit = importAppKit
    }

    #if DEBUG
    package init(fixtureRoot: String, helper: URL, role: Hello.Role = .probe,
                 importAppKit: @escaping @Sendable () throws -> Data? = { nil }) {
        paths = DaemonPaths(fixtureRoot: fixtureRoot)
        self.helper = helper
        self.fixtureRoot = fixtureRoot
        self.role = role
        self.importAppKit = importAppKit
    }
    #endif

    package func takeConnection() -> FileHandle? {
        connection.withLock { handle in
            defer { handle = nil }
            return handle
        }
    }

    package func status() throws -> DaemonStatus {
        guard let status = try negotiate(Hello(role: .probe))?.status else { throw Startup.unavailable }
        return status
    }

    package func stop(_ status: DaemonStatus, preservingWorkspace: Bool = false) throws {
        var hello = Hello(role: .probe)
        if preservingWorkspace && status.windows > 0 {
            guard status.supportsSavedStop == true else { throw Startup.savedStopUnavailable }
            hello.preserveWorkspace = true
        }
        hello.stop = status
        guard try negotiate(hello)?.status == status else { throw Startup.invalid }
    }

    package func connectOrStart(_ intent: StartIntent) async throws -> Welcome {
        let deadline = DispatchTime.now() + 5
        var delay = 50
        while true {
            try Task.checkCancellation()
            do {
                if let welcome = try connect() { return welcome }
                let existing = UnixSocket.connect(path: paths.cli, nonBlocking: true)
                if existing >= 0 {
                    close(existing)
                    guard let welcome = try connect() else { throw Startup.direct }
                    return welcome
                }
                guard errno == ENOENT || errno == ECONNREFUSED else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                guard fixtureRoot != nil || (DaemonMode.bundle != nil && paths.cli == MisttyIPC.serverSocketPath) else {
                    throw Startup.wrongVariant
                }
                try spawn(intent)
                guard let welcome = try connect() else { throw Startup.unavailable }
                return welcome
            } catch Handshake.Failure.retiring {
                guard DispatchTime.now() < deadline else { throw Handshake.Failure.retiring }
            } catch Startup.racing {
                guard DispatchTime.now() < deadline else { throw Startup.racing }
            }
            try await Task.sleep(for: .milliseconds(delay))
            delay = min(delay * 2, 500)
        }
    }

    package func connect() throws -> Welcome? {
        #if DEBUG
        if fixtureRoot != nil, ProcessInfo.processInfo.environment["MISTTY_FIXTURE_INCOMPATIBLE"] == "1" {
            return try negotiate(Hello(role: role, codec: "untested"))?.welcome
        }
        #endif
        return try negotiate(Hello(role: role))?.welcome
    }

    func negotiate(_ hello: Hello) throws -> Handshake.Reply? {
        let fd = UnixSocket.connect(path: paths.gui, nonBlocking: true)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ECONNREFUSED { return nil }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { withExtendedLifetime(handle) {} }
        guard fcntl(fd, F_SETFL, 0) == 0,
              UnixSocket.sendFrame(fd: fd, payload: try JSONEncoder().encode(hello)),
              let payload = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 10)
        else { throw Startup.timedOut }
        let reply = try JSONDecoder().decode(Handshake.Reply.self, from: payload)
        _ = try reply.validated(for: hello)
        if hello.role == .gui { connection.withLock { $0 = handle } }
        return reply
    }

    private func spawn(_ intent: StartIntent) throws {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Startup.unavailable }
        defer { close(pair[0]) }
        do {
            defer { close(pair[1]) }
            try Startup.configure(pair[0])
            try Startup.configure(pair[1])
            try launch(intent, channel: pair[1])
        }

        var canImport = intent == .GUI
        let deadline = DispatchTime.now() + 15
        while let data = UnixSocket.receiveFrame(fd: pair[0], maxSize: 64, deadline: deadline),
              let event = Startup(rawValue: String(decoding: data, as: UTF8.self)) {
            switch event {
            case .ready: return
            case .requestImport:
                guard canImport else { throw Startup.invalid }
                canImport = false
                let snapshot = try importAppKit() ?? Data("null".utf8)
                guard snapshot.count <= MisttyIPC.maxMessageSize,
                      UnixSocket.sendFrame(fd: pair[0], payload: snapshot) else { throw Startup.invalid }
            default: throw event
            }
        }
        throw Startup.timedOut
    }

    private func launch(_ intent: StartIntent, channel: Int32) throws {
        let allowed: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
                                    "LC_NUMERIC", "LC_TIME", "SSH_AUTH_SOCK"]
        let session = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        guard let fixtureRoot else {
            return try DaemonAgent.launch(intent, channel: channel, environment: session)
        }
        #if DEBUG || MISTTY_PROFILE
        func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(.init(rawValue: code) ?? .EIO) }
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawn_file_actions_adddup2(&actions, channel, Startup.fd))
        for fd in 0...Int32(2) {
            try check(posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0))
        }
        try check(posix_spawn_file_actions_addchdir_np(&actions, "/"))
        let env = ["MISTTY_FIXTURE_ROOT": fixtureRoot, "HOME": fixtureRoot, "TMPDIR": fixtureRoot,
                   "XDG_STATE_HOME": fixtureRoot, "CFFIXED_USER_HOME": fixtureRoot]
        let args = [helper.path, "--start", intent.rawValue].map { strdup($0) } + [nil]
        let vars = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (args + vars).forEach { free($0) } }
        guard !args.dropLast().contains(nil), !vars.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }
        var child: pid_t = 0
        try check(posix_spawn(&child, helper.path, &actions, &attributes, args, vars))
        let pid = child
        Thread.detachNewThread {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
        #else
        throw Startup.wrongVariant
        #endif
    }
}
