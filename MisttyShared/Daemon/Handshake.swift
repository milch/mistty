import Foundation
import os

package struct DaemonStatus: Codable, Equatable, Sendable {
    package let epoch: UUID
    package let revision: UInt64
    package let windows: Int
    package let panes: Int
    package let pid: pid_t

    package init(epoch: UUID, revision: UInt64, windows: Int, panes: Int, pid: pid_t) {
        self.epoch = epoch
        self.revision = revision
        self.windows = windows
        self.panes = panes
        self.pid = pid
    }
}

public struct Hello: Codable, Sendable {
    public enum Role: String, Codable, Sendable { case gui, probe }
    package var stop: DaemonStatus?
    public let role: Role
    public let minimum: Int
    public let maximum: Int
    public let codec: String

    public init(role: Role, minimum: Int = 1, maximum: Int = 1, codec: String = Handshake.codec) {
        self.role = role
        self.minimum = minimum
        self.maximum = maximum
        self.codec = codec
    }
}

public struct Welcome: Codable, Sendable {
    public let epoch: UUID
    public let attachment: UUID?
    public let version: Int
    public let codec: String
}

public final class Handshake: Sendable {
    public enum Failure: String, Codable, LocalizedError {
        case busy, incompatible, changed, shutdownFailed

        public var errorDescription: String? {
            switch self {
            case .busy: "Another GUI is attached."
            case .incompatible: "Incompatible daemon. Reconnect with a compatible Mistty build."
            case .changed: "The workspace changed. Check daemon status and confirm again."
            case .shutdownFailed: "Could not commit the empty workspace. Check daemon status and checkpoint permissions."
            }
        }
    }

    public struct Reply: Codable, Sendable {
        public let welcome: Welcome?
        public let error: Failure?
        package var status: DaemonStatus?

        public init(_ result: Result<Welcome, Failure>) {
            switch result {
            case .success(let value): (welcome, error) = (value, nil)
            case .failure(let reason): (welcome, error) = (nil, reason)
            }
        }
    }

    public static let codec = "ghostty-83fb95624-patches-3b4cc25a9bb3c09f-native-ReleaseFast-app-runtime-none-lib-vt-v1"
    public static let maxSize = 4096
    public let epoch = UUID()
    private let current = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    public init() {}

    public func negotiate(_ hello: Hello) throws(Failure) -> Welcome {
        guard hello.minimum <= 1, hello.maximum >= 1, hello.codec == Self.codec else {
            throw .incompatible
        }
        let attachment = hello.role == .gui ? UUID() : nil
        if let attachment {
            let granted = current.withLock { slot in
                guard slot == nil else { return false }
                slot = attachment
                return true
            }
            guard granted else { throw .busy }
        }
        return Welcome(epoch: epoch, attachment: attachment, version: 1, codec: Self.codec)
    }

    package var currentAttachment: UUID? { current.withLock { $0 } }

    public func revoke(_ attachment: UUID) {
        current.withLock { if $0 == attachment { $0 = nil } }
    }
}
