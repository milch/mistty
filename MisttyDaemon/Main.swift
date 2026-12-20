import Darwin
import Foundation
import MisttyShared
import MisttyDaemonCore

@main
enum MisttyDaemon {
    static func main() async {
        #if DEBUG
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
        guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--start",
              let intent = StartIntent(rawValue: CommandLine.arguments[2]) else { exit(EX_USAGE) }
        guard (try? Startup.configure(Startup.fd)) != nil else { exit(EX_USAGE) }
        do {
            let paths = DaemonPaths.server
            let launcher: JobLauncher
            let bundle: URL
            if let root = DaemonMode.fixtureRoot {
                let home = URL(filePath: root, directoryHint: .isDirectory)
                launcher = JobLauncher(paths: paths, home: home, name: "fixture", shell: "/bin/sh",
                                       temp: root, session: [:], useLogin: false)
                bundle = DaemonMode.bundle ?? home.appendingPathComponent("Mistty.app")
            } else {
                guard let app = DaemonMode.bundle else { throw Startup.wrongVariant }
                launcher = try JobLauncher(paths: paths)
                bundle = app
            }
            try await run(paths: paths, launcher: launcher, bundleURL: bundle, intent: intent,
                          importAppKit: Startup.receiveImport) {
                Startup.ready.send()
                close(Startup.fd)
            }
        } catch let error as Startup { error.send() }
        catch { Startup.unavailable.send() }
        exit(EX_UNAVAILABLE)
    }

    static func run(paths: DaemonPaths, launcher: JobLauncher, bundleURL: URL, intent: StartIntent = .CLI,
                    importAppKit: @Sendable () throws -> WorkspaceSnapshot? = { nil },
                    ready: @Sendable () -> Void = {}) async throws -> Never {
        let owner: SocketOwner
        let clearStaleEndpoints: () throws -> Void
        do { (owner, clearStaleEndpoints) = try SocketOwner.reserve(paths: paths) }
        catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK { throw Startup.racing }
        catch POSIXError.EADDRINUSE { throw Startup.direct }
        let handshake = Handshake()
        let workspace = WorkspaceService(handshake: handshake, launcher: launcher, bundleURL: bundleURL)
        let decision = try await workspace.initialize(owner: owner, intent: intent, importAppKit: importAppKit)
        switch decision {
        case .initialize, .import, .restore, .fresh: break
        case .choose, .recoveryRequired: throw Startup.recovery
        case .refuse, .attach: throw Startup.refused
        }
        try clearStaleEndpoints()
        let server = AttachmentServer(owner: owner, handshake: handshake, cli: CLIService(workspace: workspace))
        try await server.run(ready: ready)
    }
}
