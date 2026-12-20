#if DEBUG
import Foundation
import os
import MisttyDaemonCore
import MisttyShared

enum Probe {
    private struct Request: Decodable {
        let chunks: [Data]
        let limit: Int?
        let scrollbackLines: Int?
        let attention: Bool?
        let clipboard: Bool?
        let registry: Bool?
        let appearance: Bool?
        let recovery: Bool?
        let coldJobs: Bool?
        let checkpoint: Bool?
        let oversizedImport: Bool?
        let workspace: Bool?
        let pty: Bool?
        let stream: Bool?
        let snapshot: Bool?
        let size: GridSize?
    }

    private struct Response: Encodable {
        var text = ""
        var titleEvents: [String] = []
        var replies: [String] = []
        var deferred: [Bool] = []
    }

    static func run() async throws {
        guard let frame = readLine() else { throw CocoaError(.fileReadCorruptFile) }
        let request = try JSONDecoder().decode(Request.self, from: Data(frame.utf8))
        if request.appearance == true || request.registry == true || request.workspace == true || request.attention == true || request.clipboard == true
            || request.oversizedImport == true || request.recovery == true || request.coldJobs == true || request.checkpoint == true {
            let root = URL(filePath: "/private/tmp/mistty-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = RegistryProbe(root: root)
            let data: Data
            if request.recovery == true { data = try await fixture.recovery() }
            else if request.oversizedImport == true { data = try await fixture.oversizedImport() }
            else if request.coldJobs == true { data = try await fixture.coldJobs() }
            else if request.checkpoint == true { data = try await fixture.checkpoint() }
            else if request.clipboard == true { data = try await fixture.clipboard() }
            else if request.attention == true { data = try await fixture.attention() }
            else if request.appearance == true { data = try await fixture.appearance() }
            else if request.registry == true { data = try fixture.launch() }
            else { data = try await fixture.workspace() }
            try FileHandle.standardOutput.write(contentsOf: data + [10])
            return
        }
        if request.stream == true {
            try probeStream()
            return
        }
        if request.pty == true {
            let result = try probePTY()
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result) + [10])
            return
        }
        let limit = request.limit ?? HeadlessTerminal.maximumContinuation
        let initial = request.size ?? GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
        guard Int(initial.rows) * Int(initial.columns) <= 1_048_576,
              initial.pixelWidth <= UInt16.max, initial.pixelHeight <= UInt16.max else {
            throw HeadlessTerminal.Failure.invalidConfiguration
        }
        var terminal = try HeadlessTerminal(size: initial, limit: limit)
        var policy = TerminalPolicy()
        policy.scrollbackLines = request.scrollbackLines
        try terminal.configure(policy)
        var response = Response()
        for (index, chunk) in request.chunks.enumerated() {
            terminal.feed(chunk)
            response.titleEvents += terminal.drainTitles()
            response.replies += terminal.drainReplies().map { String(decoding: $0, as: UTF8.self) }
            if index + 1 < request.chunks.count {
                do {
                    terminal = try HeadlessTerminal(snapshot: terminal.snapshot(), limit: limit)
                    response.deferred.append(false)
                    try terminal.resize(index.isMultiple(of: 2)
                        ? GridSize(columns: 90, rows: 30, pixelWidth: 900, pixelHeight: 600)
                        : initial)
                } catch HeadlessTerminal.Failure.continuationUnavailable {
                    response.deferred.append(true)
                }
            }
        }
        if request.snapshot == true {
            try FileHandle.standardOutput.write(contentsOf: terminal.snapshot())
            return
        }
        response.text = try terminal.text()
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(response) + [10])
    }
}

extension Probe {
    private struct Report: Encodable {
        let foregroundGroup: Int32
        let shellPID: Int32
        let childGroup: Int32
        let returnedGroup: Int32
        let stty: String
        let tty: String
        let exitEvents: [Int32]
        let openMastersAfterClose: Int
        let reaped: Bool
        let failedExec: Bool
        let failedDirectory: Bool
        let detachedWriterCompleted: Bool
        let graceful, escalated, backgroundSurvived: Bool
        let explicitCloseReaped: Bool
        let heldSlaveReaped: Bool
        let fullInputDelivered: Bool
        let resizeRejected: Bool
        let writerFailed: Bool
    }

    private static func probePTY() throws -> Report {
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: cwd) }
        let size = GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
        let env = ["HOME": cwd.path, "PATH": "/bin:/usr/bin", "PS1": "READY>", "TERM": "dumb"]
        func fails(_ path: String, in directory: URL) -> Bool {
            do {
                let job = try PTYJob.spawn(argv: [path], cwd: directory, env: env, size: size)
                job.close()
                return false
            } catch { return (error as? POSIXError)?.code == .ENOENT }
        }
        func reaped(_ pid: pid_t) -> Bool {
            waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD
        }
        func until(_ condition: () throws -> Bool) throws {
            let end = ContinuousClock.now + .seconds(2)
            while try !condition() {
                guard ContinuousClock.now < end else { throw POSIXError(.ETIMEDOUT) }
                usleep(5000)
            }
        }

        let missing = cwd.appendingPathComponent("missing")
        let failedExec = fails(missing.path, in: cwd)
        let failedDirectory = fails("/bin/sh", in: missing)
        let failures = OSAllocatedUnfairLock(initialState: [POSIXError]())
        let rawJob = try PTYJob.spawn(argv: ["/bin/sleep", "10"], cwd: cwd, env: env, size: size, suspended: true)
        rawJob.close()
        try until { kill(rawJob.pid, 0) != 0 && errno == ESRCH }
        let forced = try PaneWorker(argv: ["/bin/sh", "-c", "stty raw -echo; echo waiting; exec sleep 10"],
                                    cwd: cwd, env: env, size: size, onWriterFailure: { failure in
            failures.withLock { $0.append(failure) }
        }) { _ in }
        try until { try forced.text().contains("waiting") }
        try forced.write(Data(repeating: 97, count: 131072))
        forced.close()
        forced.close()
        try until { failures.withLock { !$0.isEmpty } }
        let writerFailed = forced.writerFailure?.code == .EPIPE &&
            failures.withLock { $0.map(\.code) == [.EPIPE] }
        let explicitCloseReaped = reaped(forced.pid)
        let cleanup = try PaneWorker(argv: ["/bin/sh", "-c", """
            set -m
            trap 'head -c 262144 /dev/zero; echo ok > cleanup; exit 0' HUP
            (trap '' HUP; exec /bin/sleep 5) &
            echo $! > background
            echo armed
            read line
            """], cwd: cwd, env: env, size: size) { _ in }
        try until { try cleanup.text().contains("armed") }
        let background = try String(contentsOf: cwd.appendingPathComponent("background"), encoding: .utf8)
        guard let backgroundPID = pid_t(background.trimmingCharacters(in: .whitespacesAndNewlines)),
              getpgid(backgroundPID) == backgroundPID else { throw POSIXError(.EINVAL) }
        cleanup.close()
        let shell = try PaneWorker(argv: ["/bin/bash", "--noprofile", "--norc", "-i"],
                                   cwd: cwd, env: env, size: size) { _ in }
        try until { try shell.text().contains("READY>") }
        let command = #"/bin/sh -c 'trap "echo ok > foreground; exit 0" HUP; echo fg"ready"; read line'"#
        try shell.write(Data((command + "\n").utf8))
        try until { try shell.text().contains("fgready") && shell.foregroundGroup() != shell.pid }
        shell.close()
        let graceful = ["cleanup", "foreground"].allSatisfy {
            FileManager.default.fileExists(atPath: cwd.appendingPathComponent($0).path)
        }
        usleep(400_000)
        let backgroundSurvived = getpgid(backgroundPID) == backgroundPID && getsid(backgroundPID) == cleanup.pid
        if backgroundSurvived { kill(backgroundPID, SIGTERM) }
        let foregroundShell = try PaneWorker(argv: ["/bin/bash", "--noprofile", "--norc", "-i"],
                                             cwd: cwd, env: env, size: size) { _ in }
        try until { try foregroundShell.text().contains("READY>") }
        try foregroundShell.write(Data("/bin/sh -c 'trap \"\" HUP; echo fg\"\"armed; exec /bin/sleep 5'\n".utf8))
        try until { try foregroundShell.text().contains("fgarmed") }
        let stubbornGroup = foregroundShell.foregroundGroup()
        guard stubbornGroup > 1, stubbornGroup != foregroundShell.pid else { throw POSIXError(.EINVAL) }
        foregroundShell.close()
        try until { kill(stubbornGroup, 0) != 0 && errno == ESRCH }
        let stubborn = try PaneWorker(argv: ["/bin/sh", "-c", "trap '' HUP; echo armed; exec /bin/sleep 5"],
                                      cwd: cwd, env: env, size: size) { _ in }
        try until { try stubborn.text().contains("armed") }
        let start = ContinuousClock.now
        stubborn.close()
        let escalated = reaped(stubborn.pid) && ContinuousClock.now - start < .seconds(2)
        let heldSlave = try PaneWorker(argv: ["/bin/sh", "-c", "trap '' HUP; sleep 3 & echo held; exit 0"],
                                       cwd: cwd, env: env, size: size) { _ in }
        try until { heldSlave.foregroundGroup() == -1 && fcntl(heldSlave.masterDescriptor, F_GETFD) < 0 }
        let heldSlaveReaped = reaped(heldSlave.pid)
        let input = try PaneWorker(argv: ["/bin/sh", "-c",
            "stty raw -echo; printf '\\033]2;ready\\007'; head -c 131072 | wc -c"],
            cwd: cwd, env: env, size: size) { _ in }
        try until { input.title == "ready" }
        try input.write(Data(repeating: 97, count: 131072))
        try until { try input.text().contains("131072") }
        let fullInputDelivered = try input.text().contains("131072")
        let events = OSAllocatedUnfairLock(initialState: [Int32]())
        let job = try PaneWorker(argv: ["/bin/bash", "--noprofile", "--norc", "-i"],
                                 cwd: cwd, env: env, size: size) { status in
            events.withLock { $0.append(status) }
        }
        defer { job.close() }
        try until { try job.text().contains("READY>") }
        let foreground = job.foregroundGroup()
        try job.resize(GridSize(columns: 100, rows: 32, pixelWidth: 1000, pixelHeight: 640))
        var resizeRejected = false
        do {
            try job.resize(GridSize(columns: 0, rows: 12, pixelWidth: 0, pixelHeight: 240))
        } catch HeadlessTerminal.Failure.invalidConfiguration {
            resizeRejected = true
        }
        try job.write(Data("tty; stty size; sh -c 'echo child\"\"started; exec sleep 10'\n".utf8))
        try until {
            try job.text().contains("childstarted") && job.foregroundGroup() > 0 && job.foregroundGroup() != job.pid
        }
        let child = job.foregroundGroup()
        try job.write(Data([3]))
        try until { job.foregroundGroup() == job.pid }
        let returned = job.foregroundGroup()
        let lines = try job.text().split(separator: "\n").map(String.init)
        try job.write(Data("head -c 262144 /dev/zero; printf 'drained%s\\n' OK; exit 17\n".utf8))
        try until { events.withLock { !$0.isEmpty } }
        job.close()
        job.close()
        return Report(foregroundGroup: foreground, shellPID: job.pid, childGroup: child,
                      returnedGroup: returned, stty: lines.first { $0.contains("32 100") } ?? "",
                      tty: lines.first { $0.hasPrefix("/dev/") } ?? "",
                      exitEvents: events.withLock { $0 },
                      openMastersAfterClose: fcntl(job.masterDescriptor, F_GETFD) < 0 ? 0 : 1,
                      reaped: reaped(job.pid), failedExec: failedExec, failedDirectory: failedDirectory,
                      detachedWriterCompleted: try job.text().contains("drainedOK"),
                      graceful: graceful, escalated: escalated, backgroundSurvived: backgroundSurvived,
                      explicitCloseReaped: explicitCloseReaped, heldSlaveReaped: heldSlaveReaped,
                      fullInputDelivered: fullInputDelivered, resizeRejected: resizeRejected,
                      writerFailed: writerFailed)
    }
}
#endif

#if DEBUG
extension Probe {
    private static func probeStream() throws {
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: cwd) }
        let size = GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
        let worker = try PaneWorker(argv: ["/bin/sleep", "10"], cwd: cwd, env: [:], size: size) { _ in }
        defer { worker.close() }
        func read(_ stream: PaneSubscription) throws -> PaneFrame {
            guard let payload = stream.nextFrame() else { throw POSIXError(.EPIPE) }
            return try PaneFrame(payload: payload)
        }
        let wave = Data("🌊".utf8)
        try worker.apply(.policy(revision: 42))
        try worker.apply(.output(wave.prefix(2)))
        let stream = PaneSubscription()
        let cut = try worker.subscribe(generation: UUID(), to: stream)
        try worker.resize(GridSize(columns: 90, rows: 30, pixelWidth: 900, pixelHeight: 600))
        try worker.apply(.output(Data(wave.suffix(2))))
        guard case .snapshotHeader(let original, let revision, let length) = try read(stream).kind,
              original == size else { throw POSIXError(.EINVAL) }
        var data = Data()
        while data.count < length {
            let chunk = try read(stream)
            guard chunk.kind == .snapshotChunk(offset: data.count), chunk.cursor == cut.cursor else {
                throw POSIXError(.EINVAL)
            }
            data.append(chunk.bytes)
        }
        guard case .snapshotEnd = try read(stream).kind else { throw POSIXError(.EINVAL) }
        let replica = try HeadlessTerminal(snapshot: data)
        let geometry = try read(stream)
        let output = try read(stream)
        guard case .geometry(let grid) = geometry.kind, output.kind == .output else { throw POSIXError(.EINVAL) }
        try replica.resize(grid)
        replica.feed(output.bytes)
        let reference = try worker.text()
        let slow = PaneSubscription(limit: 1)
        _ = try worker.subscribe(generation: UUID(), to: slow)
        try worker.apply(.output(Data([65])))
        let otherPane = try PaneWorker(argv: ["/bin/echo", "progress"], cwd: cwd, env: [:], size: size) { _ in }
        defer { otherPane.close() }
        let deadline = ContinuousClock.now + .seconds(1)
        while try otherPane.text().isEmpty && ContinuousClock.now < deadline { usleep(1000) }
        let connection = PaneSubscription(budget: ConnectionBudget(limit: 1))
        _ = try worker.subscribe(generation: UUID(), to: connection)
        try worker.apply(.output(Data([66])))
        var oversizedRejected = false
        do { _ = try worker.subscribe(generation: UUID(), to: PaneSubscription(snapshotLimit: 1)) }
        catch HeadlessTerminal.Failure.snapshotTooLarge { oversizedRejected = true }
        var corrupt = data
        corrupt[0] ^= 0xff
        let paced = PaneSubscription(compact: true)
        let initial = try worker.subscribe(generation: UUID(), to: paced)
        while true {
            if case .snapshotEnd = try read(paced).kind { break }
        }
        let clock = DispatchTime.now() + .seconds(1)
        let block = Data(repeating: 65, count: 1024)
        try worker.apply(.output(block))
        let first = paced.next(blocking: false, now: clock)
        try worker.apply(.output(block))
        let deferred = paced.next(blocking: false, now: clock) == nil
        try worker.apply(.output(block))
        let batch = paced.next(blocking: false, now: clock + .milliseconds(3))
        try worker.apply(.output(wave))
        let echo = paced.next(blocking: false, now: clock + .milliseconds(3))
        try worker.apply(.output(block))
        let restart = paced.next(blocking: false, now: clock + .seconds(1))
        try worker.apply(.output(block))
        let pending = paced.next(blocking: false, now: clock + .seconds(1)) == nil
        try worker.apply(.geometry(size))
        let flushed = paced.next(blocking: false, now: clock + .seconds(1))
        let resize = paced.next(blocking: false, now: clock + .seconds(1))
        let now = clock + .seconds(2)
        try worker.apply(.output(block))
        _ = paced.next(blocking: false, now: now)
        try worker.apply(.output(block))
        let belowThreshold = paced.next(blocking: false, now: now) == nil
        try worker.apply(.output(Data(repeating: 65, count: 63 * 1024)))
        let full = paced.next(blocking: false, now: now)
        let report: [String: Any] = [
            "threshold": belowThreshold && full?.bytes.count == 64 * 1024,
            "immediate": first?.bytes == block && echo?.bytes == wave && restart?.bytes == block,
            "paced": deferred && batch?.bytes == block + block
                && batch?.cursor.sequence == initial.cursor.sequence + 2
                && batch?.lastSequence == initial.cursor.sequence + 3,
            "ordered": pending && flushed?.bytes == block && resize?.kind == .geometry(size),
            "s": cut.cursor.sequence, "events": [geometry, output].map { ["sequence": $0.cursor.sequence] },
            "replica": ["grid": try replica.text()], "reference": ["grid": reference],
            "slow": ["requiresResync": try read(slow).kind == .resync(.overflow)],
            "otherPane": ["bytesRead": try otherPane.text().utf8.count],
            "connectionOverflow": try read(connection).kind == .resync(.overflow),
            "policyRevision": revision, "oversizedRejected": oversizedRejected,
            "corruptRejected": (try? HeadlessTerminal(snapshot: corrupt)) == nil,
            "truncatedRejected": (try? HeadlessTerminal(snapshot: data.dropLast())) == nil,
        ]
        try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: report) + [10])
    }
}
#endif
