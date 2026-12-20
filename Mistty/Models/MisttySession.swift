import Foundation
import MisttyShared

@Observable
@MainActor
final class MisttySession: Identifiable {
  let id: Int
  var name: String
  var customName: String?
  /// New tabs/panes inherit this. Mutable so users can "reparent" the
  /// session (CLI `session reparent`, sidebar context menu → Change
  /// Directory…). When `customName` is nil and `name` still matches the
  /// previous directory's basename, `setDirectory(_:)` also re-syncs
  /// `name` so the sidebar label tracks the new location.
  private(set) var directory: URL
  var sshCommand: String?
  /// Set by `WindowState.activeSession.didSet`; only read at sort time in the
  /// session manager. No SwiftUI view observes it, so opt out of
  /// `@Observable` invalidation to avoid spurious re-renders on every
  /// activation flip.
  @ObservationIgnored
  var lastActivatedAt: Date = Date()
  private(set) var tabs: [MisttyTab] = []
  var activeTab: MisttyTab?

  private(set) var popups: [PopupState] = []
  var activePopup: PopupState?

  /// Closures that generate the next unique tab and pane IDs.
  @ObservationIgnored
  private(set) var tabIDGenerator: () -> Int
  @ObservationIgnored
  private(set) var paneIDGenerator: () -> Int
  @ObservationIgnored
  private(set) var popupIDGenerator: () -> Int

  private let replica: WorkspaceReplica?

  init(remote session: WorkspaceSession, replica: WorkspaceReplica) {
    self.replica = replica
    id = session.id
    name = session.name
    directory = session.directory
    tabIDGenerator = { preconditionFailure("Only the daemon allocates IDs") }
    paneIDGenerator = tabIDGenerator
    popupIDGenerator = tabIDGenerator
  }

  func project(_ session: WorkspaceSession, panes: [PaneIdentity: MisttyPane]) {
    guard let replica else { return }
    name = session.name
    customName = session.customName
    directory = session.directory
    sshCommand = session.sshCommand
    lastActivatedAt = session.lastActivatedAt
    let projected = session.tabs.map { value in
      let tab = tabs.first { $0.id == value.id } ?? MisttyTab(remote: value, replica: replica)
      tab.project(value, panes: panes)
      return tab
    }
    if !tabs.elementsEqual(projected, by: { $0 === $1 }) { tabs = projected }
    let selected = tabs.first { $0.id == session.activeTabID }
    if activeTab !== selected { activeTab = selected }
    let overlays = session.popups.compactMap { value -> PopupState? in
      guard let pane = panes[value.pane.identity] else { return nil }
      let popup = popups.first { $0.id == value.id && $0.pane === pane }
        ?? PopupState(id: value.id, definition: value.definition, pane: pane)
      popup.isVisible = value.id == session.activePopupID
      return popup
    }
    if !popups.elementsEqual(overlays, by: { $0 === $1 }) { popups = overlays }
    let visible = popups.first { $0.isVisible }
    if activePopup !== visible { activePopup = visible }
  }

  func rename(_ value: String?) {
    if let replica { replica.enqueue(.renameSession(id, value)) }
    else { customName = value }
  }

  func selectTab(_ tab: MisttyTab) {
    if let replica { replica.enqueue(.selectTab(tab.id)) }
    else { activeTab = tab }
  }

  init(
    id: Int, name: String, directory: URL, exec: String? = nil,
    customName: String? = nil,
    tabIDGenerator: @escaping () -> Int,
    paneIDGenerator: @escaping () -> Int, popupIDGenerator: @escaping () -> Int
  ) {
    replica = nil
    self.id = id
    self.name = name
    self.customName = customName
    self.directory = directory
    self.tabIDGenerator = tabIDGenerator
    self.paneIDGenerator = paneIDGenerator
    self.popupIDGenerator = popupIDGenerator
    addTab(exec: exec)
  }

  func addTab(exec: String? = nil) {
    if let replica { replica.enqueue(.createTab(session: id, exec: exec)); return }
    let tab = MisttyTab(
      id: tabIDGenerator(), directory: directory, exec: exec, paneIDGenerator: paneIDGenerator)
    tabs.append(tab)
    activeTab = tab
  }

  /// Change the session's directory. Only the session's own field and
  /// (when it was tracking the basename) `name` move — existing panes
  /// keep their live CWD. Subsequent `addTab` calls pick up the new
  /// directory.
  func setDirectory(_ newDirectory: URL) {
    if let replica { replica.enqueue(.reparentSession(id, newDirectory)); return }
    let oldBasename = directory.lastPathComponent
    directory = newDirectory
    if customName == nil && name == oldBasename {
      name = newDirectory.lastPathComponent
    }
  }

  func addTabWithPane(_ pane: MisttyPane) {
    let tab = MisttyTab(id: tabIDGenerator(), existingPane: pane, paneIDGenerator: paneIDGenerator)
    tabs.append(tab)
    activeTab = tab
  }

  /// Append a pre-constructed `MisttyTab` during restore. Bypasses `addTab`'s
  /// fresh-tab creation flow because the tab is already hydrated from a
  /// snapshot.
  func addTabByRestore(_ tab: MisttyTab) {
    tabs.append(tab)
    activeTab = tab
  }

  func closeTab(_ tab: MisttyTab) {
    if let replica { replica.enqueue(.closeTab(tab.id)); return }
    tabs.removeAll { $0.id == tab.id }
    if activeTab?.id == tab.id { activeTab = tabs.last }
    // Pane-move flows (join/break) detach the pane and only close the tab
    // once it's empty, so this only tears down surfaces that are genuinely
    // going away. See MisttyTab.closePane for why eager release is needed.
    tab.releaseAllPaneResources()
  }

  /// Reorder tabs in place. Mirrors `WindowState.moveSessions` and is the
  /// hook `.onMove` calls when the user drags a sidebar tab row.
  func moveTabs(from source: IndexSet, to destination: Int) {
    if let replica {
      var ids = tabs.map(\.id)
      ids.move(fromOffsets: source, toOffset: destination)
      replica.enqueue(.reorderTabs(session: id, ids: ids))
      return
    }
    tabs.move(fromOffsets: source, toOffset: destination)
  }

  func togglePopup(definition: PopupDefinition) {
    if let replica { replica.enqueue(.togglePopup(session: id, definition: definition)); return }
    // If popup already exists for this definition, toggle visibility
    if let existing = popups.first(where: { $0.definition.name == definition.name }) {
      if existing.isVisible {
        existing.isVisible = false
        activePopup = nil
      } else {
        // Hide any other visible popup first
        activePopup?.isVisible = false
        existing.isVisible = true
        activePopup = existing
      }
      return
    }

    activePopup?.isVisible = false
    let pane = MisttyPane(id: paneIDGenerator())
    pane.directory = popupDirectory(for: definition.cwdSource)
    // `shell_wrap` (default true) wraps the command in `sh -c '…'` so
    // multi-statement lines survive ghostty's `exec -l {cmd}` step.
    // Users running their own shell (`fish -c …`, `zsh -c …`) can opt
    // out to avoid a redundant extra shell layer.
    pane.command = definition.launchCommand
    pane.waitAfterCommand = !definition.closeOnExit
    let popup = PopupState(id: popupIDGenerator(), definition: definition, pane: pane)
    popups.append(popup)
    activePopup = popup
  }

  func openPopup(definition: PopupDefinition) {
    if let replica { replica.enqueue(.openPopup(session: id, definition: definition)); return }
    if let existing = popups.first(where: { $0.definition.name == definition.name }) {
      if !existing.isVisible {
        activePopup?.isVisible = false
        existing.isVisible = true
        activePopup = existing
      }
      return
    }
    activePopup?.isVisible = false
    let pane = MisttyPane(id: paneIDGenerator())
    pane.directory = popupDirectory(for: definition.cwdSource)
    // `shell_wrap` (default true) wraps the command in `sh -c '…'` so
    // multi-statement lines survive ghostty's `exec -l {cmd}` step.
    // Users running their own shell (`fish -c …`, `zsh -c …`) can opt
    // out to avoid a redundant extra shell layer.
    pane.command = definition.launchCommand
    pane.waitAfterCommand = !definition.closeOnExit
    let popup = PopupState(id: popupIDGenerator(), definition: definition, pane: pane)
    popups.append(popup)
    activePopup = popup
  }

  /// Wrap a user-supplied popup command in `sh -c '…'` so multi-statement
  /// commands (`cd /foo && nvim`, `echo a; echo b`) survive ghostty's
  /// `exec -l {cmd}` wrapping. Without this, ghostty has bash parse the
  /// first semicolon-delimited piece as `exec -l WORD`, which replaces
  /// bash immediately and silently drops the rest of the pipeline.
  /// POSIX single-quote escape: `'` → `'\''`.
  static func wrapPopupCommand(_ cmd: String) -> String {
    PopupDefinition.wrapPopupCommand(cmd)
  }

  /// Resolve the starting directory for a new popup pane. Falls through from
  /// live CWD → initial pane directory → session directory → home so a newly
  /// spawned pane (no OSC 7 yet) still gets a sensible value.
  private func popupDirectory(for source: PopupCwdSource) -> URL {
    switch source {
    case .session:
      return directory
    case .home:
      return FileManager.default.homeDirectoryForCurrentUser
    case .activePane:
      if let pane = activeTab?.activePane {
        return pane.currentWorkingDirectory ?? pane.directory ?? directory
      }
      return directory
    }
  }

  func closePopup(_ popup: PopupState) {
    if let replica { replica.enqueue(.closePopup(popup.id)); return }
    popups.removeAll { $0.id == popup.id }
    if activePopup?.id == popup.id { activePopup = nil }
    // Drop the popup's libghostty surface eagerly — see `MisttyTab.closePane`
    // for the rationale; same retention pattern applies to popup panes.
    popup.pane.releaseResources()
  }

  /// Tear down every libghostty surface owned by this session — all tabs'
  /// panes and all popup panes. Called when the session (or its window)
  /// is discarded. See `MisttyTab.closePane` for why eager release is
  /// required (SwiftUI cache retention; b406c48). Idempotent.
  func releaseAllResources() {
    for tab in tabs { tab.releaseAllPaneResources() }
    for popup in popups { popup.pane.releaseResources() }
  }

  func hideActivePopup() {
    if let replica {
      if let activePopup { replica.enqueue(.hidePopup(activePopup.id)) }
      return
    }
    activePopup?.isVisible = false
    activePopup = nil
  }

  func nextTab() {
    if let replica { replica.enqueue(.cycleTab(session: id, forward: true)); return }
    guard let current = activeTab,
      let index = tabs.firstIndex(where: { $0.id == current.id })
    else { return }
    activeTab = tabs[(index + 1) % tabs.count]
  }

  func prevTab() {
    if let replica { replica.enqueue(.cycleTab(session: id, forward: false)); return }
    guard let current = activeTab,
      let index = tabs.firstIndex(where: { $0.id == current.id })
    else { return }
    activeTab = tabs[(index - 1 + tabs.count) % tabs.count]
  }

  var sidebarLabel: String {
    if let customName, !customName.isEmpty {
      return customName
    }
    if let sshCommand, let host = SSHHostParser.host(from: sshCommand), !host.isEmpty {
      return host
    }
    if let cwd = activeTab?.activePane?.directory {
      return cwd.lastPathComponent
    }
    return directory.lastPathComponent
  }
}
