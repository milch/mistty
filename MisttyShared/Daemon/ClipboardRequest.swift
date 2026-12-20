import Foundation

package struct ClipboardProcess: Codable, Equatable, Sendable {
    package let group: pid_t
    package let pid: pid_t
    package let executable: String
    let seconds: UInt64
    let microseconds: UInt64

    package init?(group: pid_t) {
        guard group > 0,
              let process = ForegroundProcessResolver.current(foregroundPgid: group, followForks: false)
                ?? ForegroundProcessResolver.describe(pid: group),
              getpgid(process.pid) == group,
              let start = AgentLaunch.liveStartTime(of: process.pid)
        else { return nil }
        self.group = group
        pid = process.pid
        executable = process.executable
        (seconds, microseconds) = start
    }
}

package struct ClipboardRequest: Codable, Equatable, Sendable {
    package static let maxBytes = PaneFrame.maxChunk

    package struct Key: Codable, Equatable, Sendable {
        package let id: UUID
        package let attachment: UUID
        package let pane: PaneIdentity
        package let session: Int
        package let process: ClipboardProcess
    }

    package enum Operation: Codable, Equatable, Sendable {
        case read(text: Bool, list: Bool)
        case write(Data)
    }

    package let key: Key
    package let operation: Operation

    package init(attachment: UUID, pane: PaneIdentity, session: Int, process: ClipboardProcess,
                 operation: Operation) {
        key = Key(id: UUID(), attachment: attachment, pane: pane, session: session, process: process)
        self.operation = operation
    }
}

package enum ClipboardDecision: Codable, Equatable, Sendable {
    package enum Persistence: String, Codable, Sendable { case once, session, always }
    case deny
    case allow(text: Data?, available: Bool, persistence: Persistence)
}

package struct ClipboardReply: Codable, Equatable, Sendable {
    package let key: ClipboardRequest.Key
    package let decision: ClipboardDecision
    package let persistDenial: Bool

    package init(_ request: ClipboardRequest, _ decision: ClipboardDecision, persistDenial: Bool = false) {
        key = request.key
        self.decision = decision
        self.persistDenial = persistDenial
    }
}

package enum ClipboardEvent: Codable, Sendable {
    case request(ClipboardRequest)
    case finished(ClipboardRequest.Key, accepted: Bool)
    case closed(attachment: UUID, session: Int)
}
