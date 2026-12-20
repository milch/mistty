import Darwin
import MisttyDaemonCore

@main
enum MisttyDaemon {
    static func main() {
        #if DEBUG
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
