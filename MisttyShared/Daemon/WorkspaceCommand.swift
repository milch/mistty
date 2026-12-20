import Foundation

package struct WorkspaceRequest: Codable, Equatable, Sendable {
    package let id: UUID
    package let baseRevision: UInt64
    package let command: WorkspaceCommand

    package init(id: UUID, baseRevision: UInt64, command: WorkspaceCommand) {
        self.id = id
        self.baseRevision = baseRevision
        self.command = command
    }
}

package struct WorkspaceChange: Codable, Equatable, Sendable {
    package let revision: UInt64
    package let commandID: UUID?
    package let state: WorkspaceState
    package let liveBanner: PaneIdentity?

    package init(revision: UInt64, commandID: UUID?, state: WorkspaceState, liveBanner: PaneIdentity? = nil) {
        self.liveBanner = liveBanner
        self.revision = revision
        self.commandID = commandID
        self.state = state
    }
}

package enum WorkspaceCommand: Codable, Equatable, Sendable {
    case createWindow(sidebarVisible: Bool = true)
    case focusWindow(Int)
    case setSidebar(window: Int, visible: Bool)
    case closeWindow(Int)
    case reopenWindow

    case createSession(window: Int, name: String, directory: URL, customName: String? = nil,
                       exec: String? = nil, sshCommand: String? = nil)
    case renameSession(Int, String?)
    case reparentSession(Int, URL)
    case selectSession(Int)
    case cycleSession(window: Int, forward: Bool)
    case reorderSessions(window: Int, ids: [Int])
    case closeSession(Int)

    case createTab(session: Int, title: String? = nil, exec: String? = nil)
    case renameTab(Int, String?)
    case selectTab(Int)
    case cycleTab(session: Int, forward: Bool)
    case reorderTabs(session: Int, ids: [Int])
    case closeTab(Int)

    case split(PaneIdentity, SplitDirection, inheritSSH: Bool = false)
    case movePane(PaneIdentity, toTab: Int, direction: SplitDirection)
    case breakPane(PaneIdentity)
    case focusPane(PaneIdentity)
    case navigate(PaneIdentity, NavigationDirection)
    case swap(PaneIdentity, NavigationDirection)
    case toggleZoom(PaneIdentity)
    case rotate(PaneIdentity)
    case resize(PaneIdentity, delta: CGFloat, along: SplitDirection?)
    case resizeCells(PaneIdentity, cells: Int, along: SplitDirection)
    case resizeDivider(PaneIdentity, PaneIdentity, delta: CGFloat)
    case standardLayout(tab: Int, layout: StandardLayout)
    case closePane(PaneIdentity)

    case openPopup(session: Int, definition: PopupDefinition)
    case togglePopup(session: Int, definition: PopupDefinition)
    case hidePopup(Int)
    case closePopup(Int)
}

package enum WorkspaceError: Error, Codable, Equatable {
    case staleRevision(current: UInt64)
    case stalePane
    case notFound
    case invalidOperation
}
