import Foundation
import MisttyShared

package actor WorkspaceService {
    private let model = WorkspaceModel()

    package init() {}

    package var state: WorkspaceState { model.state }
    package var revision: UInt64 { model.revision }

    package func execute(_ request: WorkspaceRequest) throws -> WorkspaceChange {
        try model.execute(request)
    }

    package func generated(_ command: WorkspaceCommand) throws -> WorkspaceChange {
        try model.generated(command)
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
