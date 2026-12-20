import Foundation
import MisttyShared

@Observable
@MainActor
final class WorkspaceReplica {
    private struct Pending {
        let command: WorkspaceCommand
        let completion: (Result<Void, Error>) -> Void
    }

    private(set) var state = WorkspaceState()
    private(set) var revision: UInt64 = 0
    private(set) var isReady = false
    var connectionMessage = "Connecting to Mistty daemon…"
    private(set) var commandMessage: String?
    private var dismissal: Task<Void, Never>?

    var statusMessage: String? {
        isReady ? commandMessage : isAttached ? "Refreshing workspace…" : connectionMessage
    }

    private func report(_ message: String) {
        dismissal?.cancel()
        commandMessage = message
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.commandMessage = nil }
        }
    }

    var isAttached: Bool { write != nil }
    var onChange: ((WorkspaceState) -> Void)?
    var onDisconnect: (() -> Void)?
    var onBanner: ((PaneIdentity) -> Void)?

    var onShow: ((PaneIdentity) -> (() -> Void)?)?
    var onFocus: ((PaneIdentity?, UInt64) -> Void)?
    private var subscriptions: [PaneIdentity: () -> Void] = [:]
    private var focus: (pane: PaneIdentity, sequence: UInt64)?

    func setVisible(_ panes: [PaneIdentity]) {
        let next = isReady ? Set(panes) : []
        if let focus, !next.contains(focus.pane) { review(nil) }
        for pane in subscriptions.keys where !next.contains(pane) {
            subscriptions.removeValue(forKey: pane)?()
        }
        for pane in panes where next.contains(pane) && subscriptions[pane] == nil {
            subscriptions[pane] = onShow?(pane)
        }
    }

    func review(_ pane: MisttyPane?) {
        guard isReady, let pane, subscriptions[pane.identity] != nil,
              pane.surfaceViewIfLoaded?.remote != nil else {
            guard focus != nil else { return }
            focus = nil
            onFocus?(nil, 0)
            return
        }
        let sequence = pane.attention.sequence
        guard focus?.pane != pane.identity || focus?.sequence != sequence else { return }
        focus = (pane.identity, sequence)
        onFocus?(pane.identity, sequence)
    }

    private var write: ((GUIControl) -> Bool)?
    private var queue: [Pending] = []
    private var inFlight: UUID?

    var pendingWindowFocus: Int? {
        for pending in queue.reversed() {
            if case .focusWindow(let id) = pending.command { return id }
        }
        return nil
    }

    func attach(_ snapshot: WorkspaceChange, write: @escaping (GUIControl) -> Bool) throws {
        guard self.write == nil else { throw POSIXError(.EISCONN) }
        self.write = write
        do { try replace(snapshot) }
        catch {
            self.write = nil
            throw error
        }
    }

    func replace(_ snapshot: WorkspaceChange) throws {
        guard write != nil, !isReady, snapshot.commandID == nil, snapshot.liveBanner == nil else {
            throw POSIXError(.EPROTO)
        }
        isReady = true
        revision = snapshot.revision
        state = snapshot.state
        onChange?(state)
    }

    func apply(_ change: WorkspaceChange) throws {
        guard isReady else { return }
        guard revision < .max, change.revision == revision + 1 else {
            try resync(WorkspaceError.staleRevision(current: change.revision))
            return
        }
        var accepted: Pending?
        if let id = change.commandID {
            guard id == inFlight else { throw POSIXError(.EPROTO) }
            accepted = queue.removeFirst()
            inFlight = nil
        }
        revision = change.revision
        state = change.state
        onChange?(state)
        if let pane = change.liveBanner { onBanner?(pane) }
        accepted?.completion(.success(()))
        startNext()
    }

    func reject(_ id: UUID, error: WorkspaceError) throws {
        guard isReady else { return }
        guard inFlight == id else { throw POSIXError(.EPROTO) }
        if case .staleRevision = error {
            try resync(error)
        } else {
            inFlight = nil
            let rejected = queue.removeFirst()
            report("The daemon rejected that change. Check the selected pane or window.")
            rejected.completion(.failure(error))
            startNext()
        }
    }

    private func resync(_ error: Error) throws {
        isReady = false
        setVisible([])
        if !queue.isEmpty { report("Workspace changed. Check pending edits before trying again.") }
        failPending(error)
        guard write?(.resync) == true else { throw POSIXError(.ECONNRESET) }
    }

    func enqueue(_ command: WorkspaceCommand, completion: @escaping (Result<Void, Error>) -> Void = { _ in }) {
        guard isReady else { completion(.failure(POSIXError(.ENOTCONN))); return }
        guard queue.count < 64 else {
            report("Too many pending changes. Try again in a moment.")
            completion(.failure(POSIXError(.ENOBUFS)))
            return
        }
        queue.append(Pending(command: command, completion: completion))
        startNext()
    }

    func send(_ command: WorkspaceCommand) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            enqueue(command) { continuation.resume(with: $0) }
        }
    }

    private func startNext() {
        guard isReady, inFlight == nil, let next = queue.first else { return }
        let request = WorkspaceRequest(id: UUID(), baseRevision: revision, command: next.command)
        inFlight = request.id
        if write?(.command(request)) != true { disconnect() }
    }

    private func failPending(_ error: Error) {
        let pending = queue
        queue.removeAll()
        inFlight = nil
        for item in pending { item.completion(.failure(error)) }
    }

    func disconnect() {
        guard write != nil else { return }
        write = nil
        connectionMessage = "Disconnected from Mistty daemon"
        isReady = false
        setVisible([])
        failPending(POSIXError(.ECONNRESET))
        onDisconnect?()
    }
}

extension WorkspaceWindow {
    var visiblePanes: [PaneIdentity] {
        guard let session = activeSession, let tab = session.activeTab else { return [] }
        var panes = tab.panes.filter { tab.zoomedPaneID == nil || $0.id == tab.zoomedPaneID }.map(\.identity)
        if let popup = session.activePopup { panes.append(popup.pane.identity) }
        return panes
    }
}
