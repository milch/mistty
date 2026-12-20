import Darwin
import Foundation
import MisttyShared
import MisttyDaemonCore

@main
enum MisttyDaemon {
    static func main() async {
        #if DEBUG
        let args = CommandLine.arguments
        if args.count >= 5, args[1] == "--proof-root", args[3] == "--" {
            let root = URL(fileURLWithPath: args[2], isDirectory: true)
            guard args[2] == "/private/tmp/" + root.lastPathComponent,
                  root.lastPathComponent.hasPrefix("mistty-") else { exit(EX_USAGE) }
            do {
                let server = try AttachmentServer(paths: DaemonPaths(fixtureRoot: root.path)) { epoch in
                    let env = ["HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
                               "TERM": "xterm-256color", "LANG": "en_US.UTF-8", "TMPDIR": root.path]
                    return try PaneWorker(argv: Array(args.dropFirst(4)), cwd: root, env: env,
                                          size: GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480),
                                          epoch: epoch) { _ in }
                }
                try server.run()
            } catch { exit(EX_UNAVAILABLE) }
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--serve-fixture" {
            let root = CommandLine.arguments[2]
            let prefix = "/private/tmp/mistty-"
            guard root.hasPrefix(prefix), UUID(uuidString: String(root.dropFirst(prefix.count))) != nil else {
                exit(EX_USAGE)
            }
            do {
                let paths = DaemonPaths(fixtureRoot: root)
                let home = URL(filePath: root, directoryHint: .isDirectory)
                let launcher = JobLauncher(paths: paths, home: home, name: "fixture", shell: "/bin/sh",
                                           temp: root, session: [:], useLogin: false)
                try await run(paths: paths, launcher: launcher, bundleURL: home.appendingPathComponent("Mistty.app"))
            } catch { exit(EX_UNAVAILABLE) }
        }
        if CommandLine.arguments.dropFirst() == ["--probe"] {
            do { try await Probe.run() } catch { exit(EX_DATAERR) }
            return
        }
        if CommandLine.arguments.dropFirst() == ["--check-vt"] {
            guard VTVersion.check() else { exit(EXIT_FAILURE) }
            print("VT_OK")
            return
        }
        #endif
        exit(EX_USAGE)
    }

    static func run(paths: DaemonPaths, launcher: JobLauncher, bundleURL: URL, intent: StartIntent = .CLI,
                    importAppKit: @Sendable () throws -> WorkspaceSnapshot? = { nil }) async throws -> Never {
        let owner = try SocketOwner.acquire(paths: paths)
        let handshake = Handshake()
        let workspace = WorkspaceService(handshake: handshake, launcher: launcher, bundleURL: bundleURL)
        let decision = try await workspace.initialize(owner: owner, intent: intent, importAppKit: importAppKit)
        switch decision {
        case .initialize, .import, .restore, .fresh: break
        case .choose, .recoveryRequired: exit(EX_TEMPFAIL)
        case .refuse, .attach: exit(EX_DATAERR)
        }
        let server = try AttachmentServer(owner: owner, handshake: handshake, cli: CLIService(workspace: workspace)) {
            fd, _ in
            _ = UnixSocket.readExact(fd: fd, count: 1)
        }
        try server.run()
    }
}
