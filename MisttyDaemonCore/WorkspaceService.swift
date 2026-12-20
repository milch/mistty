import Foundation
import MisttyShared

package actor WorkspaceService {
    private let model = WorkspaceModel()

    package nonisolated let epoch: UUID
    let launcher: JobLauncher
    let bundleURL: URL
    private(set) var popups: [PopupDefinition]
    private lazy var registry = PaneRegistry(epoch: epoch) { [weak self] pane, event in
        Task { await self?.handle(pane, event) }
    }

    package init(handshake: Handshake, launcher: JobLauncher, bundleURL: URL) {
        epoch = handshake.epoch
        self.launcher = launcher
        self.bundleURL = bundleURL
        popups = (try? PopupDefinition.load(home: launcher.home)) ?? []
    }

    func reloadConfig() throws {
        do { popups = try PopupDefinition.load(home: launcher.home) }
        catch { throw MisttyIPC.error(.operationFailed, "Could not reload config.toml") }
        try registry.reloadConfig()
    }

    package var workerCount: Int { registry.count }
    package func worker(_ pane: PaneIdentity) -> PaneWorker? { registry.worker(pane) }

    private func handle(_ pane: PaneIdentity, _ event: PaneRegistry.Event) {
        guard registry.worker(pane) != nil else { return }
        if case .exited(let status, true) = event {
            _ = try? model.update(pane, .exited(status))
            return
        }
        if let popup = state.sessions.flatMap(\.popups).first(where: { $0.pane.identity == pane }) {
            _ = try? generated(.closePopup(popup.id))
        } else {
            _ = try? generated(.closePane(pane))
        }
    }

    private func prepare(_ command: WorkspaceCommand, from old: WorkspaceState, to next: WorkspaceState) throws {
        try registry.reconcile(from: old, to: next, command: command, bundleURL: bundleURL, launcher: launcher)
    }

    package var state: WorkspaceState { model.state }
    package var revision: UInt64 { model.revision }

    package func execute(_ request: WorkspaceRequest) throws -> WorkspaceChange {
        try model.execute(request) { try prepare(request.command, from: $0, to: $1) }
    }

    package func generated(_ command: WorkspaceCommand) throws -> WorkspaceChange {
        try model.generated(command) { try prepare(command, from: $0, to: $1) }
    }

    package func update(_ pane: PaneIdentity, _ event: WorkspacePaneUpdate) throws -> WorkspaceChange {
        try model.update(pane, event)
    }

    package func subscribe() -> AsyncStream<WorkspaceChange> {
        model.subscribe { [weak self] id in
            Task { await self?.unsubscribe(id) }
        }
    }

    private func unsubscribe(_ id: UUID) {
        model.unsubscribe(id)
    }
}
