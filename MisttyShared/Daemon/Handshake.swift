import Foundation
import os

package struct DaemonStatus: Codable, Equatable, Sendable {
    package let epoch: UUID
    package let revision: UInt64
    package let windows: Int
    package let panes: Int
    package let supportsSavedStop: Bool?
    package let pid: pid_t
    private let upgrade: UpgradeAction?
    package var action: UpgradeAction { upgrade ?? .keepOwner }

    package init(epoch: UUID, revision: UInt64, windows: Int, panes: Int, pid: pid_t,
                 action: UpgradeAction = .keepOwner) {
        self.epoch = epoch
        self.revision = revision
        self.windows = windows
        self.panes = panes
        supportsSavedStop = true
        self.pid = pid
        upgrade = action == .keepOwner ? nil : action
    }
}

public struct Hello: Codable, Sendable {
    public enum Role: String, Codable, Sendable { case gui, probe }
    package var stop: DaemonStatus?
    package var preserveWorkspace: Bool?
    package let compactFrames: Bool?
    public let role: Role
    public let minimum: Int
    public let maximum: Int
    public let codec: String
    public let build: String?

    public init(role: Role, minimum: Int = 1, maximum: Int = 1, codec: String = Handshake.codec,
                build: String = Handshake.build) {
        compactFrames = true
        self.role = role
        self.minimum = minimum
        self.maximum = maximum
        self.codec = codec
        self.build = build
    }
}

public struct Welcome: Codable, Sendable {
    package let compactFrames: Bool?
    public let epoch: UUID
    public let attachment: UUID?
    public let version: Int
    public let codec: String
    public let build: String?
}

public final class Handshake: Sendable {
    public enum Failure: String, Codable, LocalizedError {
        case busy, incompatible, changed, shutdownFailed, withdrawalFailed, retiring

        public var errorDescription: String? {
            switch self {
            case .busy: "Another GUI is attached."
            case .retiring: "The idle daemon is retiring for an update. Try again shortly."
            case .incompatible: "Incompatible daemon. Reconnect with a compatible Mistty build."
            case .changed: "The workspace changed. Check daemon status and confirm again."
            case .withdrawalFailed: "Sessions ended, but a stale daemon socket remains. Check socket permissions before restarting."
            case .shutdownFailed: "Could not save the workspace checkpoint. Check daemon status and checkpoint permissions."
            }
        }
    }

    package struct Incompatibility: LocalizedError {
        let client: String
        let daemon: String

        package var errorDescription: String? {
            "Mistty build \(client) is incompatible with daemon build \(daemon). Your jobs are still running. " +
            "Reconnect with a compatible build. To end all sessions, use that build’s mistty-cli daemon stop --yes."
        }
    }

    public struct Reply: Codable, Sendable {
        private let daemonBuild: String?
        public let welcome: Welcome?
        public let error: Failure?
        package var status: DaemonStatus?

        public init(_ result: Result<Welcome, Failure>) {
            daemonBuild = Handshake.build
            switch result {
            case .success(let value): (welcome, error) = (value, nil)
            case .failure(let reason): (welcome, error) = (nil, reason)
            }
        }

        package func validated(for hello: Hello) throws -> Welcome {
            let mismatch = Incompatibility(client: hello.build ?? "unknown",
                                           daemon: welcome?.build ?? daemonBuild ?? "unknown")
            if error == .incompatible { throw mismatch }
            if let error { throw error }
            guard let welcome, (welcome.attachment != nil) == (hello.role == .gui),
                  status == nil || status?.epoch == welcome.epoch else { throw Startup.invalid }
            guard welcome.version == 1, hello.minimum <= welcome.version, hello.maximum >= welcome.version,
                  welcome.codec == hello.codec, welcome.codec == Handshake.codec else { throw mismatch }
            return welcome
        }
    }

    public static let build: String = {
        guard let app = DaemonMode.bundle else { return "0.0.0" }
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleVersion"] as? String else { return "unknown" }
        return version
    }()

    public static let codec = "ghostty-83fb95624-patches-966606220a2da365-native-ReleaseFast-app-runtime-none-lib-vt-v1"
    public static let maxSize = 4096
    public let epoch = UUID()
    private let ownerBuild = Handshake.build
    private let state = OSAllocatedUnfairLock(initialState: (attachment: UUID?.none, guiBuild: String?.none, newerBundle: false))

    public init() {}

    public func negotiate(_ hello: Hello, admitting: Bool = true) throws(Failure) -> Welcome {
        guard hello.minimum <= 1, hello.maximum >= 1, hello.codec == Self.codec else {
            throw .incompatible
        }
        guard admitting else { throw .retiring }
        let attachment = hello.role == .gui ? UUID() : nil
        if let attachment {
            let granted = state.withLock {
                guard $0.attachment == nil else { return false }
                $0.attachment = attachment
                $0.guiBuild = hello.build ?? "unknown"
                return true
            }
            guard granted else { throw .busy }
        }
        return Welcome(compactFrames: hello.compactFrames, epoch: epoch, attachment: attachment,
                       version: 1, codec: Self.codec, build: ownerBuild)
    }

    package func scheduleUpgrade(for hello: Hello) -> Bool {
        guard hello.role == .gui, UpgradePolicy.isNewer(hello.build, than: ownerBuild) else { return false }
        return state.withLock {
            guard !$0.newerBundle, $0.attachment != nil else { return false }
            $0.newerBundle = true
            return true
        }
    }

    package func upgradeAction(activeSessions: Int) -> UpgradeAction {
        state.withLock {
            UpgradePolicy.decide(activeSessions: activeSessions, attached: $0.attachment != nil,
                                 newerBundle: $0.newerBundle)
        }
    }

    package var currentAttachment: UUID? { state.withLock { $0.attachment } }

    package var attachedBuild: String? { state.withLock { $0.guiBuild } }

    public func revoke(_ attachment: UUID) {
        state.withLock {
            guard $0.attachment == attachment else { return }
            $0.attachment = nil
            $0.guiBuild = nil
        }
    }
}
