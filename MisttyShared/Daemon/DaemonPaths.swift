import Foundation

public struct DaemonPaths: Sendable {
    public let directory: String
    public let cli: String
    public let gui: String
    public let lock: String
    public let recovery: String

    public static var server: Self { Self(cli: MisttyIPC.serverSocketPath) }

    package static var client: Self { Self(cli: MisttyIPC.socketPath) }

    private init(cli: String) {
        self.cli = cli
        directory = (cli as NSString).deletingLastPathComponent
        let base = (cli as NSString).deletingPathExtension
        gui = base + "-gui.sock"
        lock = base + ".lock"
        recovery = base + "-recovery.json"
    }

    #if DEBUG
    public init(fixtureRoot: String, dev: Bool = false) {
        self.init(cli: fixtureRoot + (dev ? "/mistty-dev.sock" : "/mistty.sock"))
    }
    #endif
}
