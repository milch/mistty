import Foundation

public enum MisttyIPC {
    public static let errorDomain = "com.mistty.error"

    /// Env var the main app sets on spawned shells so `mistty-cli` from inside
    /// a Mistty pane always talks back to the *same* Mistty instance, even
    /// when both dev and release builds are running.
    public static let socketPathEnvVar = "MISTTY_SOCKET"

    /// Path the app binds its listener to. Always bundle-path derived —
    /// never the env var, so launching the dev app from a shell whose env
    /// happens to contain `MISTTY_SOCKET` from a release instance doesn't
    /// make the dev app try to bind the release socket.
    public static var serverSocketPath: String {
        if let root = DaemonMode.fixtureRoot {
            return root + "/mistty\(buildVariantSuffix()).sock"
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Mistty/mistty\(buildVariantSuffix()).sock").path
    }

    /// Path the CLI connects to. Prefers the env var (set by the main app on
    /// every spawned shell) so a CLI call from inside a Mistty pane reaches
    /// *that* instance even when both dev and release are running. Falls
    /// back to the bundle-path-derived default for CLI invocations from
    /// outside any Mistty shell.
    public static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment[socketPathEnvVar],
           !override.isEmpty {
            return override
        }
        return serverSocketPath
    }

    /// Returns `-dev` when this binary is running from inside a `Mistty-dev.app`
    /// bundle, empty otherwise. Lets dev and release builds bind to distinct
    /// sockets so their CLIs don't stomp on each other when both apps are
    /// running. The CLI bundled inside each `.app` resolves the same suffix
    /// by walking up its own executable path, so release CLI → release socket,
    /// dev CLI → dev socket.
    private static func buildVariantSuffix() -> String {
        buildVariantSuffix(forExecutablePath: DaemonMode.executable.path)
    }

    /// Pure implementation, exposed for unit tests.
    internal static func buildVariantSuffix(forExecutablePath executable: String?) -> String {
        guard let executable else { return "" }
        var path = executable as NSString
        while path.length > 1 {
            let last = path.lastPathComponent
            if last.hasSuffix(".app") {
                let name = (last as NSString).deletingPathExtension
                return name == "Mistty-dev" ? "-dev" : ""
            }
            path = path.deletingLastPathComponent as NSString
        }
        return ""
    }

    public static let maxMessageSize: UInt32 = 16 * 1024 * 1024  // 16 MB

    /// Wire protocol version the CLI sends as `"v"` in each request. v0
    /// (key absent) = legacy client: the server replies to errors with
    /// plain text. v1+: the server replies with the structured JSON below.
    public static let protocolVersion = 1

    public enum ErrorCode: Int {
        case entityNotFound = 1
        case invalidArgument = 2
        case operationFailed = 3
    }

    public static func error(_ code: ErrorCode, _ message: String) -> NSError {
        NSError(
            domain: errorDomain,
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    /// Structured error payload carried after the 0x01 status byte for
    /// v1+ clients. Codable so both ends share one definition.
    public struct WireError: Codable, Equatable {
        public let code: Int
        public let message: String

        public init(code: Int, message: String) {
            self.code = code
            self.message = message
        }
    }

    /// Encode an error for the wire. Errors minted by `MisttyIPC.error`
    /// keep their code; foreign errors map to `.operationFailed`.
    public static func encodeWireError(_ error: Error) -> Data {
        let ns = error as NSError
        let code = ns.domain == errorDomain
            ? (ErrorCode(rawValue: ns.code) ?? .operationFailed)
            : .operationFailed
        let wire = WireError(code: code.rawValue, message: ns.localizedDescription)
        return (try? JSONEncoder().encode(wire)) ?? Data(ns.localizedDescription.utf8)
    }

    /// Decode a structured wire error; nil when the payload is legacy
    /// plain text (old server) or otherwise unparseable.
    public static func decodeWireError(_ data: Data) -> (code: ErrorCode, message: String)? {
        guard let wire = try? JSONDecoder().decode(WireError.self, from: data) else { return nil }
        return (ErrorCode(rawValue: wire.code) ?? .operationFailed, wire.message)
    }
}
