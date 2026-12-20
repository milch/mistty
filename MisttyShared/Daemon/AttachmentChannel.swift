import Darwin
import Foundation
import os

package protocol AttachmentControl: Codable, Sendable {
    static var maxSize: Int { get }
}

package enum GUIControl: AttachmentControl {
    package static let maxSize = 1024 * 1024

    case subscribe(PaneIdentity, generation: UUID)
    case unsubscribe(PaneIdentity, generation: UUID)
    case viewport(UUID, PaneCursor, String?)
    case reload
    case command(WorkspaceRequest)
    case resync
    case clipboard(ClipboardReply)
    case focus(PaneIdentity?, through: UInt64)
}

package enum DaemonControl: AttachmentControl {
    package static let maxSize = Int(MisttyIPC.maxMessageSize)

    case viewport(UUID, PaneCursor)
    case reloaded(UInt64)
    case reloadFailed
    case snapshot(WorkspaceChange)
    case change(WorkspaceChange)
    case rejected(UUID, WorkspaceError)
    case clipboard(ClipboardEvent)
}

package enum AttachmentFrame<Control: AttachmentControl>: Sendable {
    case control(Control)
    case pane(PaneFrame)

    package init(payload: Data) throws {
        guard payload.count <= Control.maxSize else { throw POSIXError(.EMSGSIZE) }
        switch payload.first {
        case 0: self = .control(try JSONDecoder().decode(Control.self, from: payload.dropFirst()))
        case 1: self = .pane(try PaneFrame(payload: Data(payload.dropFirst())))
        default: throw POSIXError(.EPROTO)
        }
    }

    package func payload() throws -> Data {
        let payload: Data
        switch self {
        case .control(let value): payload = try Data([0]) + JSONEncoder().encode(value)
        case .pane(let frame): payload = try Data([1]) + frame.payload()
        }
        guard payload.count <= Control.maxSize else { throw POSIXError(.EMSGSIZE) }
        return payload
    }
}

package final class AttachmentChannel<Outbound: AttachmentControl, Inbound: AttachmentControl>: Sendable {
    private struct State {
        var closed = false
        var available = max(Outbound.maxSize, 2 * GUIControl.maxSize)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let writer = DispatchQueue(label: "mistty.attachment.writer")
    private let socket: FileHandle

    package init(socket: FileHandle) throws {
        try Startup.configure(socket.fileDescriptor)
        self.socket = socket
    }

    package func read(deadline: DispatchTime? = nil) throws -> AttachmentFrame<Inbound> {
        guard let payload = UnixSocket.receiveFrame(fd: socket.fileDescriptor, maxSize: Inbound.maxSize,
                                                    deadline: deadline) else { throw POSIXError(.ECONNRESET) }
        return try AttachmentFrame(payload: payload)
    }

    package func enqueue(_ frame: AttachmentFrame<Outbound>,
                         completion: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        guard let payload = try? frame.payload() else { return false }
        let cost = max(payload.count, 4096)
        let reserved: Int
        switch frame {
        case .pane: reserved = GUIControl.maxSize
        case .control: reserved = 0
        }
        return state.withLock { state in
            guard !state.closed, state.available >= cost + reserved else { return false }
            state.available -= cost
            writer.async { [self] in
                let sent = !self.state.withLock { $0.closed }
                    && UnixSocket.sendFrame(fd: socket.fileDescriptor, payload: payload)
                if !sent { disconnect() }
                self.state.withLock { $0.available += cost }
                completion?(sent)
            }
            return true
        }
    }

    package func flush() async -> Bool {
        await withCheckedContinuation { continuation in
            writer.async { [self] in
                continuation.resume(returning: state.withLock { !$0.closed })
            }
        }
    }

    package func disconnect() {
        let wasClosed = state.withLock {
            defer { $0.closed = true }
            return $0.closed
        }
        if !wasClosed { shutdown(socket.fileDescriptor, SHUT_RDWR) }
    }
}
