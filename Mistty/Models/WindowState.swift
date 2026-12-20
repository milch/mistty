import AppKit
import Foundation
import MisttyShared

@Observable
@MainActor
final class WindowState {
  let id: Int
  unowned let store: WindowsStore
  private(set) var sessions: [MisttySession] = []
  var activeSession: MisttySession? {
    didSet {
      if store.replica == nil { activeSession?.lastActivatedAt = Date() }
    }
  }
  /// Per-window sidebar visibility. Seeded from `config.sidebarVisible`
  /// (Settings → "Show Sidebar by Default") at construction and toggled by
  /// the `misttyToggleSidebar` notification handler in `WindowRootView`.
  /// Previously a shared `@AppStorage("sidebarVisible")` — moving it onto
  /// `WindowState` is what makes multiple windows show/hide their sidebars
  /// independently.
  var sidebarVisible: Bool
  #if DEBUG
    var fixtureInset: CGFloat = 0
  #endif

  init(id: Int, store: WindowsStore, sidebarVisible: Bool? = nil) {
    self.id = id
    self.store = store
    self.sidebarVisible = sidebarVisible ?? MisttyConfig.current.sidebarVisible
  }

  func project(_ window: WorkspaceWindow, panes: [PaneIdentity: MisttyPane], replica: WorkspaceReplica) {
    sidebarVisible = window.sidebarVisible
    let projected = window.sessions.map { value in
      let session = sessions.first { $0.id == value.id } ?? MisttySession(remote: value, replica: replica)
      session.project(value, panes: panes)
      return session
    }
    if !sessions.elementsEqual(projected, by: { $0 === $1 }) { sessions = projected }
    let selected = sessions.first { $0.id == window.activeSessionID }
    if selected !== activeSession { activeSession = selected }
  }

  var terminalInputPane: MisttyPane? {
    activeSession?.activePopup?.pane ?? activeSession?.activeTab?.activePane
  }

  var copyModeInputPane: MisttyPane? {
    guard store.replica == nil || activeSession?.activePopup == nil else { return nil }
    return activeSession?.activeTab?.activePane
  }

  func selectSession(_ session: MisttySession) {
    if let replica = store.replica { replica.enqueue(.selectSession(session.id)) }
    else { activeSession = session }
  }

  func startSession(name: String, directory: URL, customName: String? = nil, sshCommand: String? = nil) {
    if let replica = store.replica {
      replica.enqueue(.createSession(window: id, name: name, directory: directory,
                                     customName: customName, sshCommand: sshCommand))
    } else {
      createSession(name: name, directory: directory, exec: sshCommand, customName: customName)
        .sshCommand = sshCommand
    }
  }

  // MARK: - Session lifecycle

  @discardableResult
  func createSession(
    name: String, directory: URL, exec: String? = nil, customName: String? = nil
  ) -> MisttySession {
    let session = MisttySession(
      id: store.generateSessionID(),
      name: name,
      directory: directory,
      exec: exec,
      customName: customName,
      tabIDGenerator: { [weak store] in store?.generateTabID() ?? 0 },
      paneIDGenerator: { [weak store] in store?.generatePaneID() ?? 0 },
      popupIDGenerator: { [weak store] in store?.generatePopupID() ?? 0 }
    )
    sessions.append(session)
    activeSession = session
    return session
  }

  func closeSession(_ session: MisttySession) {
    if let replica = store.replica { replica.enqueue(.closeSession(session.id)); return }
    sessions.removeAll { $0.id == session.id }
    if activeSession?.id == session.id { activeSession = sessions.last }
    session.releaseAllResources()
    ClipboardPermissionCoordinator.shared.clearSession(session.id)
  }

  /// Append a fully-constructed `MisttySession` during restore. Bypasses
  /// `createSession`'s fresh-id + default-tab flow because the session is
  /// already hydrated from a snapshot.
  func appendRestoredSession(_ session: MisttySession) {
    sessions.append(session)
  }

  // MARK: - Navigation

  func nextSession() {
    if let replica = store.replica { replica.enqueue(.cycleSession(window: id, forward: true)); return }
    guard let current = activeSession,
      let index = sessions.firstIndex(where: { $0.id == current.id }),
      sessions.count > 1
    else { return }
    activeSession = sessions[(index + 1) % sessions.count]
  }

  func prevSession() {
    if let replica = store.replica { replica.enqueue(.cycleSession(window: id, forward: false)); return }
    guard let current = activeSession,
      let index = sessions.firstIndex(where: { $0.id == current.id }),
      sessions.count > 1
    else { return }
    activeSession = sessions[(index - 1 + sessions.count) % sessions.count]
  }

  func moveActiveSessionUp() {
    guard let current = activeSession,
      let index = sessions.firstIndex(where: { $0.id == current.id }),
      index > 0
    else { return }
    moveSessions(from: IndexSet(integer: index), to: index - 1)
  }

  func moveActiveSessionDown() {
    guard let current = activeSession,
      let index = sessions.firstIndex(where: { $0.id == current.id }),
      index < sessions.count - 1
    else { return }
    moveSessions(from: IndexSet(integer: index), to: index + 2)
  }

  func moveSessions(from source: IndexSet, to destination: Int) {
    if let replica = store.replica {
      var ids = sessions.map(\.id)
      ids.move(fromOffsets: source, toOffset: destination)
      replica.enqueue(.reorderSessions(window: id, ids: ids))
      return
    }
    sessions.move(fromOffsets: source, toOffset: destination)
  }

  // MARK: - Lookup convenience

  func activePaneInfo() -> (session: MisttySession, tab: MisttyTab, pane: MisttyPane)? {
    guard let session = activeSession,
      let tab = session.activeTab,
      let pane = tab.activePane
    else { return nil }
    return (session, tab, pane)
  }
}
