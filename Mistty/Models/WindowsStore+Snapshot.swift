import Foundation
import MisttyShared

extension WindowsStore {
  /// Snapshot one window. Shared by takeSnapshot() (quit-restore) and
  /// closeWindow() (recently-closed stack) so a new snapshot field can't
  /// be added to one path and silently dropped from the other.
  func snapshotWindow(_ window: WindowState, includeProgramResume: Bool = true) -> WindowSnapshot {
    WindowSnapshot(
      id: window.id,
      sessions: window.sessions.map { session in
        SessionSnapshot(
          id: session.id,
          name: session.name,
          customName: session.customName,
          directory: session.directory,
          sshCommand: session.sshCommand,
          lastActivatedAt: session.lastActivatedAt,
          tabs: session.tabs.map { tab in
            let paneLookup = Dictionary(uniqueKeysWithValues: tab.panes.map { ($0.id, $0) })
            return TabSnapshot(
              id: tab.id,
              customTitle: tab.customTitle,
              directory: tab.directory,
              layout: snapshotLayout(tab.layout.root, panes: paneLookup, includeProgramResume: includeProgramResume),
              activePaneID: tab.activePane?.id
            )
          },
          activeTabID: session.activeTab?.id
        )
      },
      activeSessionID: window.activeSession?.id
    )
  }

  func takeSnapshot(includeProgramResume: Bool = MisttyConfig.current.restore.programResume) -> WorkspaceSnapshot {
    WorkspaceSnapshot(
      version: WorkspaceSnapshot.currentVersion,
      windows: windows.map { snapshotWindow($0, includeProgramResume: includeProgramResume) },
      activeWindowID: activeWindow?.id
    )
  }

  func restore(from snapshot: WorkspaceSnapshot, config: RestoreConfig) {
    if let unsupported = snapshot.unsupportedVersion {
      DebugLog.shared.log(
        "restore",
        "unsupported snapshot version \(unsupported); starting empty")
      return
    }

    // Clear current state. Windows are stored fresh from snapshot.
    let existing = windows
    for state in existing { closeWindow(state) }

    var maxWindowID = 0, maxSessionID = 0, maxTabID = 0, maxPaneID = 0

    for windowSnap in snapshot.windows {
      maxWindowID = max(maxWindowID, windowSnap.id)
      let state = WindowState(id: windowSnap.id, store: self)

      restoreSessions(
        from: windowSnap.sessions, into: state, config: config, mintSessionIDs: false,
        maxSessionID: &maxSessionID, maxTabID: &maxTabID, maxPaneID: &maxPaneID)

      if let activeID = windowSnap.activeSessionID,
         let active = state.sessions.first(where: { $0.id == activeID }) {
        state.activeSession = active
      } else {
        state.activeSession = state.sessions.first
      }

      // Push to the FIFO queue; mounting WindowRootViews claim it on appear.
      pendingRestoreStates.append(state)
    }

    advanceIDCounters(
      windowMax: maxWindowID,
      sessionMax: maxSessionID,
      tabMax: maxTabID,
      paneMax: maxPaneID,
      popupMax: 0)

    // activeWindow is wired up post-mount once the NSWindows actually exist.
    pendingActiveWindowID = snapshot.activeWindowID
  }

  /// Rehydrate sessions from snapshots into `state`. `mintSessionIDs` is
  /// true for reopen-closed-window (session IDs are surfaced via
  /// sidebar/IPC; a stale ID across close/reopen would be confusing) and
  /// false for quit-restore (IDs preserved; counters advanced by caller).
  func restoreSessions(
    from snapshots: [SessionSnapshot], into state: WindowState,
    config: RestoreConfig, mintSessionIDs: Bool,
    maxSessionID: inout Int, maxTabID: inout Int, maxPaneID: inout Int
  ) {
    let tabIDGen: () -> Int = { [weak self] in self?.generateTabID() ?? 0 }
    let paneIDGen: () -> Int = { [weak self] in self?.generatePaneID() ?? 0 }
    let popupIDGen: () -> Int = { [weak self] in self?.generatePopupID() ?? 0 }

    for sessionSnap in snapshots {
      maxSessionID = max(maxSessionID, sessionSnap.id)
      let session = MisttySession(
        id: mintSessionIDs ? generateSessionID() : sessionSnap.id,
        name: sessionSnap.name,
        directory: sessionSnap.directory,
        exec: nil,
        customName: sessionSnap.customName,
        tabIDGenerator: tabIDGen,
        paneIDGenerator: paneIDGen,
        popupIDGenerator: popupIDGen
      )
      session.sshCommand = sessionSnap.sshCommand
      session.lastActivatedAt = sessionSnap.lastActivatedAt

      for tab in session.tabs { session.closeTab(tab) }

      for tabSnap in sessionSnap.tabs {
        maxTabID = max(maxTabID, tabSnap.id)
        let tab = Self.restoreTab(
          from: tabSnap, paneIDGen: paneIDGen,
          config: config, maxPaneID: &maxPaneID)
        for pane in tab.panes {
          guard let session = pane.pendingAgentSession, let completion = session.completion else { continue }
          attentionSequence += 1
          pane.attention.apply(
            .agent(session.agent, .done), viewed: completion == .reviewed, sequence: attentionSequence)
        }
        session.addTabByRestore(tab)
      }

      if let activeTabID = sessionSnap.activeTabID,
         let activeTab = session.tabs.first(where: { $0.id == activeTabID }) {
        session.activeTab = activeTab
      } else {
        session.activeTab = session.tabs.first
      }

      state.appendRestoredSession(session)
    }
  }

  // Snapshot restore helpers:

  static func restoreTab(
    from snapshot: TabSnapshot,
    paneIDGen: @escaping () -> Int,
    config: RestoreConfig,
    maxPaneID: inout Int
  ) -> MisttyTab {
    var panes: [Int: MisttyPane] = [:]
    let rootNode = restoreLayoutNode(
      snapshot.layout, config: config, panes: &panes, maxPaneID: &maxPaneID)

    guard let firstPane = panes.values.first else {
      let pane = MisttyPane(id: paneIDGen())
      let tab = MisttyTab(id: snapshot.id, existingPane: pane, paneIDGenerator: paneIDGen)
      return tab
    }
    let tab = MisttyTab(
      id: snapshot.id, existingPane: firstPane, paneIDGenerator: paneIDGen)
    tab.customTitle = snapshot.customTitle
    tab.layout = PaneLayout(root: rootNode)
    // Hand the tab every restored pane in one shot — without this only
    // `firstPane` lives in `tab.panes`, and `refreshPanesFromLayout`
    // would drop every other leaf because its lookup couldn't find them.
    tab.installPanes(Array(panes.values))

    if let activeID = snapshot.activePaneID,
       let active = tab.panes.first(where: { $0.id == activeID }) {
      tab.activePane = active
    } else {
      tab.activePane = tab.panes.first
    }

    return tab
  }

  static func restoreLayoutNode(
    _ snapshot: LayoutNodeSnapshot,
    config: RestoreConfig,
    panes: inout [Int: MisttyPane],
    maxPaneID: inout Int
  ) -> PaneLayoutNode {
    switch snapshot {
    case .leaf(let paneSnap):
      maxPaneID = max(maxPaneID, paneSnap.id)
      let pane = MisttyPane(id: paneSnap.id)
      pane.directory = resolveCWD(paneSnap.directory)
      pane.currentWorkingDirectory = resolveCWD(paneSnap.currentWorkingDirectory)
      let resume = paneSnap.agentSession?.resumeCommand
      if resume == nil, config.programResume, let saved = paneSnap.programResume,
        let directory = pane.programResume.prepare(saved)
      {
        pane.currentWorkingDirectory = directory
        pane.command = #""$MISTTY_BIN_DIR/../../MacOS/mistty-cli" resume-program"#
      } else if let command = resume ?? paneSnap.captured.flatMap(config.resolve) {
        if resume != nil { pane.pendingAgentSession = paneSnap.agentSession }
        pane.command = command
      }
      if pane.command != nil {
        pane.useCommandField = false
        pane.execInitialInput = false
      }
      panes[paneSnap.id] = pane
      return .leaf(pane.id)
    case .split(let dir, let a, let b, let ratio):
      let aNode = restoreLayoutNode(a, config: config, panes: &panes, maxPaneID: &maxPaneID)
      let bNode = restoreLayoutNode(b, config: config, panes: &panes, maxPaneID: &maxPaneID)
      let direction: SplitDirection = (dir == .horizontal) ? .horizontal : .vertical
      return .split(direction, aNode, bNode, CGFloat(ratio))
    }
  }

  static func resolveCWD(_ url: URL?) -> URL? {
    guard let url else { return nil }
    let path = url.path
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
      return url
    }
    return FileManager.default.homeDirectoryForCurrentUser
  }

  func snapshotLayout(
    _ node: PaneLayoutNode, panes: [Int: MisttyPane], includeProgramResume: Bool = true
  ) -> LayoutNodeSnapshot {
    switch node {
    case .leaf(let paneID):
      guard let pane = panes[paneID] else {
        // Stale leaf — the pane was removed from `tab.panes` but the
        // layout enum is still being traversed. Emit a placeholder so
        // the snapshot can still be written; the restored layout will
        // drop the orphaned leaf.
        return .leaf(pane: PaneSnapshot(id: paneID))
      }
      let agentSession = pane.restorableAgentSession
      let program = agentSession == nil && includeProgramResume ? pane.programResume.record : nil
      var captured: CapturedProcess?
      if agentSession == nil, program == nil, let process = ForegroundProcessResolver.current(for: pane) {
        captured = CapturedProcess(executable: process.executable, argv: process.argv, pid: process.pid)
      }
      return .leaf(pane: PaneSnapshot(
        id: pane.id,
        directory: pane.directory,
        currentWorkingDirectory: pane.currentWorkingDirectory,
        captured: captured,
        agentSession: agentSession,
        programResume: program
      ))
    case .empty:
      assertionFailure("PaneLayoutNode.empty in live tree at snapshot time")
      return .leaf(pane: PaneSnapshot(id: 0))
    case .split(let dir, let a, let b, let ratio):
      return .split(
        direction: dir == .horizontal ? .horizontal : .vertical,
        a: snapshotLayout(a, panes: panes, includeProgramResume: includeProgramResume),
        b: snapshotLayout(b, panes: panes, includeProgramResume: includeProgramResume),
        ratio: Double(ratio)
      )
    }
  }
}
