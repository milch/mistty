import Foundation

/// Server identity returned by `getVersion`. Encoded as JSON over the
/// IPC socket — keep this struct + its keys stable so older CLIs can
/// still parse responses from a newer server.
public struct VersionResponse: Codable, Sendable, Equatable {
    public let version: String
    public let bundleIdentifier: String

    public let daemonBuild: String?
    public let guiBuild: String?

    public init(version: String, bundleIdentifier: String, daemonBuild: String? = nil, guiBuild: String? = nil) {
        self.daemonBuild = daemonBuild
        self.guiBuild = guiBuild
        self.version = version
        self.bundleIdentifier = bundleIdentifier
    }
}
