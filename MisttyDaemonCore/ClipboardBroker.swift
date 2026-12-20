import Foundation
import MisttyShared
import os

public final class ClipboardBroker: Sendable {
    package typealias Enqueue = @Sendable (ClipboardEvent) -> Bool
    private struct Pending {
        let key: ClipboardRequest.Key
        let deadline: ContinuousClock.Instant
        let signal: DispatchSemaphore
        var decision: ClipboardDecision?
    }

    private struct Paste {
        let id = UUID()
        let process: ClipboardProcess
        let stream: PaneSubscription
        let cursor: PaneCursor
        let data: Data
        let deadline: ContinuousClock.Instant
    }

    private struct State {
        var attachment: UUID?
        var enqueue: Enqueue?
        var sessions: [PaneIdentity: Int] = [:]
        var pending: [UUID: Pending] = [:]
        var pastes: [PaneIdentity: Paste] = [:]

        mutating func invalidate(_ pane: PaneIdentity? = nil) {
            for (id, wait) in pending where pane == nil || wait.key.pane == pane {
                pending.removeValue(forKey: id)?.signal.signal()
            }
            if let pane { pastes.removeValue(forKey: pane) }
            else { pastes.removeAll() }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let handshake: Handshake
    private let now: @Sendable () -> ContinuousClock.Instant

    package init(handshake: Handshake, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.handshake = handshake
        self.now = now
    }

    package func attach(_ attachment: UUID, enqueue: @escaping Enqueue) {
        state.withLock {
            guard handshake.currentAttachment == attachment else { return }
            $0.invalidate()
            $0.attachment = attachment
            $0.enqueue = enqueue
        }
    }

    package func cancel(attachment: UUID) {
        state.withLock {
            guard $0.attachment == attachment else { return }
            $0.attachment = nil
            $0.enqueue = nil
            $0.invalidate()
        }
    }

    func hide(_ pane: PaneIdentity, attachment: UUID) {
        state.withLock {
            if $0.attachment == attachment { $0.invalidate(pane) }
        }
    }

    func invalidatePolicy() { state.withLock { $0.invalidate() } }

    package func bind(_ pane: PaneIdentity, session: Int?) {
        state.withLock {
            guard $0.sessions[pane] != session else { return }
            $0.invalidate(pane)
            $0.sessions[pane] = session
        }
    }

    func close(session: Int) {
        let target = state.withLock { ($0.attachment, $0.enqueue) }
        if let id = target.0, target.1?(.closed(attachment: id, session: session)) != true {
            cancel(attachment: id)
        }
    }

    package func reply(_ reply: ClipboardReply) -> Bool {
        state.withLock { state in
            let key = reply.key
            guard let wait = state.pending[key.id], wait.key == key, wait.decision == nil,
                  handshake.currentAttachment == key.attachment, now() < wait.deadline else { return false }
            if case .allow(let text, _, _) = reply.decision, let text, text.count > ClipboardRequest.maxBytes {
                return false
            }
            state.pending[key.id]?.decision = reply.decision
            wait.signal.signal()
            return true
        }
    }

    package func resolve(_ request: ClipboardRequest, deadline: ContinuousClock.Instant) -> ClipboardDecision {
        resolve(request, deadline: deadline) {
            ClipboardProcess(group: request.key.process.group) == request.key.process
        }
    }

    private func resolve(_ request: ClipboardRequest, deadline: ContinuousClock.Instant,
                         verified: () -> Bool) -> ClipboardDecision {
        let key = request.key
        let signal = DispatchSemaphore(value: 0)
        guard let enqueue = state.withLock({ state -> Enqueue? in
            guard handshake.currentAttachment == key.attachment, state.attachment == key.attachment,
                  state.sessions[key.pane] == key.session, state.pending[key.id] == nil,
                  now() < deadline, let enqueue = state.enqueue else { return nil }
            state.pending[key.id] = Pending(key: key, deadline: deadline, signal: signal)
            return enqueue
        }) else { return .deny }
        let sent = enqueue(.request(request))
        if sent {
            let remaining = now().duration(to: deadline).components
            let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            _ = signal.wait(timeout: .now() + max(0, seconds))
        }
        let valid = sent && verified()
        let decision = state.withLock { state -> ClipboardDecision? in
            guard let wait = state.pending.removeValue(forKey: key.id), valid, now() < deadline,
                  handshake.currentAttachment == key.attachment else { return nil }
            return wait.decision
        }
        if sent, !enqueue(.finished(key, accepted: decision != nil)) {
            cancel(attachment: key.attachment)
            return .deny
        }
        return decision ?? .deny
    }

    func forgetPaste(_ pane: PaneIdentity) {
        _ = state.withLock { $0.pastes.removeValue(forKey: pane) }
    }

    func rememberPaste(_ data: Data, pane: PaneIdentity, attachment: UUID, process: ClipboardProcess,
                       stream: PaneSubscription) {
        guard let paste = state.withLock({ state -> Paste? in
            guard state.attachment == attachment, handshake.currentAttachment == attachment,
                  state.sessions[pane] != nil, let cursor = stream.readyCursor, cursor.pane == pane else { return nil }
            let paste = Paste(process: process, stream: stream, cursor: cursor, data: data, deadline: now() + .seconds(5))
            state.pastes[pane] = paste
            return paste
        }) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self, id = paste.id] in
            self?.state.withLock {
                if $0.pastes[pane]?.id == id { $0.pastes[pane] = nil }
            }
        }
    }

    package func handle(_ operation: ClipboardRequest.Operation, pane: PaneIdentity, attachment: UUID?,
                granted: Bool, stream: PaneSubscription? = nil, foreground: () -> ClipboardProcess?) -> ClipboardDecision {
        guard let attachment, handshake.currentAttachment == attachment,
              let session = state.withLock({ $0.attachment == attachment ? $0.sessions[pane] : nil }),
              let process = foreground() else { return .deny }
        if granted, case .read(true, let list) = operation,
           let paste = state.withLock({ $0.attachment == attachment ? $0.pastes.removeValue(forKey: pane) : nil }),
           paste.process == process, now() < paste.deadline, paste.stream === stream,
           paste.cursor == stream?.readyCursor,
           handshake.currentAttachment == attachment {
            return .allow(text: paste.data, available: list, persistence: .once)
        }
        let request = ClipboardRequest(attachment: attachment, pane: pane, session: session,
                                       process: process, operation: operation)
        return resolve(request, deadline: now() + .seconds(15)) { foreground() == process }
    }
}
