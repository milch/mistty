import Darwin
import Foundation
import MisttyShared
import MisttyDaemonCore

@main
enum MisttyDaemon {
    static func main() {
        #if DEBUG
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--serve-fixture" {
            let root = CommandLine.arguments[2]
            let prefix = "/private/tmp/mistty-"
            guard root.hasPrefix(prefix), UUID(uuidString: String(root.dropFirst(prefix.count))) != nil else {
                exit(EX_USAGE)
            }
            do {
                let server = try AttachmentServer(paths: DaemonPaths(fixtureRoot: root), cli: { _ in }) { fd, _ in
                    _ = UnixSocket.readExact(fd: fd, count: 1)
                }
                try server.run()
            } catch { exit(EX_UNAVAILABLE) }
        }
        if CommandLine.arguments.dropFirst() == ["--probe"] {
            do { try Probe.run() } catch { exit(EX_DATAERR) }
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
}
