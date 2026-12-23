import Foundation

package struct WorkspaceState: Codable, Equatable, Sendable {
    package var windows: [WorkspaceWindow] = []
    package var activeWindowID: Int?
    package var canReopenWindow = false

    package init() {}

    package var activeWindow: WorkspaceWindow? { windows.first { $0.id == activeWindowID } }
    package var activeSession: WorkspaceSession? { activeWindow?.activeSession }
    package var activeTab: WorkspaceTab? { activeSession?.activeTab }
    package var activePane: WorkspacePane? { activeTab?.activePane }
    package var sessions: [WorkspaceSession] { windows.flatMap(\.sessions) }
    package var tabs: [WorkspaceTab] { sessions.flatMap(\.tabs) }
    package var panes: [WorkspacePane] {
        sessions.flatMap { $0.tabs.flatMap(\.panes) + $0.popups.map(\.pane) }
    }
}

package struct WorkspaceWindow: Identifiable, Codable, Equatable, Sendable {
    package var id: Int
    package var sidebarVisible: Bool
    package var sessions: [WorkspaceSession] = []
    package var activeSessionID: Int?
    package var activeSession: WorkspaceSession? { sessions.first { $0.id == activeSessionID } }
}

package struct WorkspaceSession: Identifiable, Codable, Equatable, Sendable {
    package var id: Int
    package var name: String
    package var customName: String?
    package var directory: URL
    package var sshCommand: String?
    package var lastActivatedAt = Date()
    package var tabs: [WorkspaceTab] = []
    package var activeTabID: Int?
    package var popups: [WorkspacePopup] = []
    package var activePopupID: Int?

    package var activeTab: WorkspaceTab? { tabs.first { $0.id == activeTabID } }
    package var activePopup: WorkspacePopup? { popups.first { $0.id == activePopupID } }

    mutating func reparent(_ directory: URL) {
        if customName == nil && name == self.directory.lastPathComponent {
            name = directory.lastPathComponent
        }
        self.directory = directory
    }

    mutating func add(_ tab: WorkspaceTab) {
        tabs.append(tab)
        activeTabID = tab.id
    }

    mutating func removeTab(at index: Int) {
        if tabs.remove(at: index).id == activeTabID { activeTabID = tabs.last?.id }
    }
}

package struct WorkspacePopup: Identifiable, Codable, Equatable, Sendable {
    package let id: Int
    package let definition: PopupDefinition
    package var pane: WorkspacePane
}

package struct WorkspaceTab: Identifiable, Codable, Equatable, Sendable {
    package let id: Int
    package let directory: URL
    package var customTitle: String?
    package var panes: [WorkspacePane]
    package var activePaneID: Int
    package var zoomedPaneID: Int?
    package var layout: SplitTree

    package var activePane: WorkspacePane? { panes.first { $0.id == activePaneID } }
    package var displayTitle: String { customTitle ?? activePane?.processTitle ?? "Shell" }

    init(id: Int, pane: WorkspacePane, title: String? = nil, directory: URL? = nil) {
        self.id = id
        self.directory = directory ?? pane.directory
        customTitle = title
        panes = [pane]
        activePaneID = pane.id
        layout = SplitTree(root: .leaf(pane.id))
    }

    mutating func focus(_ id: Int) {
        activePaneID = id
        if zoomedPaneID != id { zoomedPaneID = nil }
    }

    mutating func insert(_ pane: WorkspacePane, beside target: Int, direction: SplitDirection) {
        layout.split(pane: target, direction: direction, newPane: pane.id)
        panes.append(pane)
        sortPanes()
        focus(pane.id)
    }

    mutating func sortPanes() {
        let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) })
        panes = layout.leafIDs.compactMap { byID[$0] }
    }

    mutating func remove(_ id: Int) {
        layout.remove(pane: id)
        panes.removeAll { $0.id == id }
        if activePaneID == id, let next = panes.last { focus(next.id) }
    }
}

package struct TerminalProgress: Codable, Equatable, Sendable {
    package let state: Int
    package let percent: Int?

    package init(state: Int, percent: Int?) {
        self.state = state
        self.percent = percent
    }
}

package struct WorkspacePane: Identifiable, Codable, Equatable, Sendable {
    package var identity: PaneIdentity
    package var directory: URL
    package var currentWorkingDirectory: URL?
    package var processTitle: String?
    package var remoteShell: Bool?
    package var foregroundScrollAgent: Bool? = false
    package var attention = PaneAttention()
    package var agentSession: AgentSessionSnapshot?
    package var bellSequence: UInt64?
    package var progress: TerminalProgress?
    package var exitStatus: Int32?
    package var size = GridSize(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0)
    package var id: Int { identity.id }
}
