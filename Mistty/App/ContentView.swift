import AppKit
import GhosttyKit
import MisttyShared
import SwiftUI

struct ContentView: View {
  var state: WindowState
  var windowsStore: WindowsStore
  var commandRouter: WindowCommandRouter
  var configStore: ConfigStore
  @State private var tabBarOverride: TabBarVisibilityOverride = .auto
  @SceneStorage("sidebarWidth") var sidebarWidth: Double = 220
  @State private var daemonSidebarWidth: CGFloat = 220
  @State var showingSessionManager = false
  @State private var sessionManagerVM: SessionManagerViewModel?
  @State private var eventMonitor: Any?
  @State private var directoryPickerVM: DirectoryPickerViewModel?
  @State private var directoryPickerMonitor: Any?
  @State private var reparentTargetSessionID: Int?
  @State private var windowModeMonitor: Any?
  @State private var previousActiveTab: MisttyTab?
  @State private var copyModeMonitor: Any?
  @State private var hintModifierMonitor: Any?
  @State private var ctrlNavMonitor: Any?
  @State private var shortcutMonitor: ShortcutMonitor?

  /// Stateless orchestrator for copy-mode search/scroll/yank/hints. The view
  /// keeps the NSEvent-monitor plumbing and per-pane state storage; the math
  /// lives here behind `TerminalContentReading` (unit-tested separately).
  private let copyModeController = CopyModeController()

  var body: some View {
    contentWithNotifications
      .onReceive(NotificationCenter.default.publisher(for: .misttyConfigDidReload)) { _ in
        shortcutMonitor?.updateConfig(MisttyConfig.current.shortcuts)
      }
      .onAppear {
        commandRouter.register(windowID: state.id) { command in
          handleWindowCommand(command)
        }
      }
      .onDisappear {
        commandRouter.unregister(windowID: state.id)
      }
      .onReceive(NotificationCenter.default.publisher(for: AttentionFocus.willJumpToPane)) { notification in
        guard let window = notification.object as? NSWindow,
          window === windowsStore.trackedNSWindow(byId: state.id)?.window
        else { return }
        showingSessionManager = false
        if directoryPickerVM != nil { dismissDirectoryPicker(restoreFocus: false) }
      }
      .onReceive(NotificationCenter.default.publisher(for: AttentionFocus.terminalFocusChanged)) { notification in
        guard let surface = notification.object as? TerminalSurfaceView,
          let window = surface.window,
          window === windowsStore.trackedNSWindow(byId: state.id)?.window,
          window.isKeyWindow
        else { return }
        windowsStore.scheduleAttentionReview()
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
        windowsStore.scheduleAttentionReview()
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
        windowsStore.scheduleAttentionReview()
      }
      .onChange(of: state.activeSession?.activeTab?.activePane?.id, initial: true) { _, _ in
        guard windowsStore.isActiveTerminalWindow(state: state) else { return }
        windowsStore.scheduleAttentionReview()
      }
      .onChange(of: state.activeSession?.activePopup?.pane.identity ?? state.activeSession?.activeTab?.activePane?.identity) { _, _ in
        guard windowsStore.replica != nil, !showingSessionManager, directoryPickerVM == nil,
              let window = windowsStore.trackedNSWindow(byId: state.id)?.window,
              !AttentionFocus.hasTextResponder(in: window) else { return }
        let pane = state.activeSession?.activePopup?.pane ?? state.activeSession?.activeTab?.activePane
        pane?.focusKeyboardInput()
      }
  }

  private func presentSessionManager(attentionOnly: Bool) {
    windowsStore.attentionFocusAttempt = nil
    if showingSessionManager, sessionManagerVM?.attentionOnly == attentionOnly { return }
    let vm = SessionManagerViewModel(
      state: state, windowsStore: windowsStore, attentionOnly: attentionOnly)
    sessionManagerVM = vm
    showingSessionManager = true
    removeKeyMonitor()
    installKeyMonitor(vm: vm)
  }

  /// Single sink for window-scoped commands routed by `WindowCommandRouter`.
  /// Each arm is the verbatim body of the `.onReceive` block it replaced —
  /// the per-window `isActiveTerminalWindow` guards were deleted because the
  /// router already resolved the single target window before dispatching.
  private func handleWindowCommand(_ command: WindowCommand) {
    switch command {
    case .newTab(let plain):
      addTab(inheritSsh: !plain)
    case .splitHorizontal(let plain):
      splitPane(direction: .horizontal, inheritSsh: !plain)
    case .splitVertical(let plain):
      splitPane(direction: .vertical, inheritSsh: !plain)
    case .sessionManager:
      presentSessionManager(attentionOnly: false)
    case .nextAttention:
      switch windowsStore.attentionReview {
      case .none: break
      case .focus(let paneID):
        if let vm = sessionManagerVM {
          vm.confirmAttention(paneID: paneID) { showingSessionManager = false }
        } else {
          windowsStore.focusAttention(paneID: paneID)
        }
      case .picker:
        presentSessionManager(attentionOnly: true)
      }
    case .closePane:
      handleClosePane()
    case .closeTab:
      handleCloseTab()
    case .reparentSession(let sessionID):
      let targetID = sessionID ?? state.activeSession?.id
      guard let targetID,
        let session = state.sessions.first(where: { $0.id == targetID })
      else { return }
      windowsStore.attentionFocusAttempt = nil
      reparentTargetSessionID = targetID
      directoryPickerVM = DirectoryPickerViewModel(excluding: [session.directory])
    case .windowMode:
      handleWindowMode()
    case .copyMode:
      handleCopyMode()
    case .yankHints(let action):
      handleYankHints(action: action)
    case .togglePopup(let name):
      handlePopupToggle(name: name)
    case .focusTab(let index):
      guard let session = state.activeSession,
        index < session.tabs.count
      else { return }
      session.selectTab(session.tabs[index])
    case .focusSession(let index):
      guard index < state.sessions.count else { return }
      state.selectSession(state.sessions[index])
    case .nextTab:
      state.activeSession?.nextTab()
    case .prevTab:
      state.activeSession?.prevTab()
    case .nextSession:
      state.nextSession()
    case .prevSession:
      state.prevSession()
    case .moveSessionUp:
      state.moveActiveSessionUp()
    case .moveSessionDown:
      state.moveActiveSessionDown()
    case .toggleTabBar:
      let configured = configuredTabBarShow()
      withAnimation(.easeInOut(duration: 0.15)) {
        tabBarOverride = tabBarOverride.toggled(configuredShow: configured)
      }
    }
  }

  private var contentWithNotifications: some View {
    contentWithOverlays
      .onReceive(NotificationCenter.default.publisher(for: .misttyScrollChanged)) { _ in
        guard windowsStore.isActiveTerminalWindow(state: state) else { return }
        guard let pane = state.activeSession?.activeTab?.activePane,
              var copyState = pane.copyModeState,
              copyState.isHinting,
              let source = copyState.hint?.source else { return }
        copyModeController.populateHintMatches(
          &copyState, source: source, reader: pane.surfaceView)
        pane.copyModeState = copyState
      }
      .onReceive(NotificationCenter.default.publisher(for: .ghosttySetTitle)) { notification in
        handleSetTitle(notification)
      }
      .onReceive(NotificationCenter.default.publisher(for: .ghosttyRingBell)) { notification in
        handleRingBell(notification)
      }
      .onReceive(NotificationCenter.default.publisher(for: .ghosttyPwd)) { notification in
        handlePwd(notification)
      }
      .onChange(of: windowsStore.activeWindow?.id) { _, newActive in
        // When this window becomes the focused terminal window, clear its
        // active tab's bell so the dock badge drops. Pre-multi-window the
        // tab-id onChange below handled "user looked at the bell tab", but
        // window switches don't change activeTab.id, so we need this
        // additional hook for the cross-window case.
        guard newActive == state.id else { return }
        if windowsStore.replica == nil, let tab = state.activeSession?.activeTab, tab.hasBell {
          tab.hasBell = false
          windowsStore.updateDockBadge()
        }
        // Restore popup focus on window switch. The popup pane lives in a
        // SwiftUI overlay; when the window resigns key and later becomes
        // key again, AppKit's first-responder auto-restore loses to the
        // background pane's `viewDidMoveToWindow` grab, so the user ends
        // up typing into the pane behind the popup.
        if let popup = state.activeSession?.activePopup, popup.isVisible {
          popup.pane.focusKeyboardInput()
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        windowsStore.scheduleAttentionReview()
        // Cmd+Tab back into Mistty doesn't change activeWindow.id (the same
        // window was already key), so the activeWindow onChange doesn't
        // fire. Listen for app activation directly and clear the focused
        // window's active-tab bell. The isActiveTerminalWindow guard
        // makes only the focused window's ContentView act.
        guard windowsStore.isActiveTerminalWindow(state: state) else { return }
        if windowsStore.replica == nil, let tab = state.activeSession?.activeTab, tab.hasBell {
          tab.hasBell = false
          windowsStore.updateDockBadge()
        }
        // Same popup-focus restore as the window-switch path above; AppKit's
        // first-responder auto-restore is unreliable for views hosted in
        // SwiftUI overlays.
        if let popup = state.activeSession?.activePopup, popup.isVisible {
          popup.pane.focusKeyboardInput()
        }
        // Local NSEvent monitors don't fire while Mistty is in the
        // background, so a shift release outside the app would otherwise
        // leave `hint.shiftHeld == true` and freeze the toast preview on
        // the uppercase action. Reconcile from `NSEvent.modifierFlags`
        // (class property — reports the live OS state regardless of focus).
        reconcileHintShiftHeld()
      }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
        windowsStore.scheduleAttentionReview()
        // We can't observe key state while in the background; assume the
        // user will have released shift by the time they come back, and
        // reconcile for sure on the next didBecomeActive.
        guard windowsStore.isActiveTerminalWindow(state: state) else { return }
        clearHintShiftHeld()
      }
      .onChange(of: state.activeSession?.activeTab?.id) { _, _ in
        if windowsStore.replica == nil { state.activeSession?.activeTab?.hasBell = false }
        windowsStore.updateDockBadge()
        // Window mode is ephemeral (tmux-style prefix). When the user switches
        // away to a different session/tab, clear it from the tab we're leaving
        // so it doesn't appear "stuck" on return — and drop the global
        // keyDown monitor, which otherwise acts on whatever tab is active
        // now (not the one we activated it for).
        let newTab = state.activeSession?.activeTab
        if let prev = previousActiveTab, prev !== newTab, prev.isWindowModeActive {
          prev.windowModeState = .inactive
        }
        if newTab?.isWindowModeActive != true {
          removeWindowModeMonitor()
        }
        previousActiveTab = newTab
      }
      .onReceive(NotificationCenter.default.publisher(for: .ghosttyCloseSurface)) { notification in
        handleCloseSurface(notification)
      }
  }

  private var contentWithOverlays: some View {
    VStack(spacing: 0) {
      mainContent
      let enabled = configStore.config.ui.toolbar.show
      let counts = enabled ? windowsStore.attentionCounts : AttentionCounts()
      if AttentionToolbar.visible(enabled: enabled, tracked: counts.tracked, pending: counts.pending) {
        AttentionToolbar(counts: counts, shortcuts: configStore.config.shortcuts) { command in
          commandRouter.dispatch(command)
        }
      }
    }
      .overlay { sessionManagerOverlay }
      .overlay { directoryPickerOverlay }
      .overlay { popupOverlay }
      .onChange(of: showingSessionManager) { _, isShowing in
        if !isShowing {
          removeKeyMonitor()
          let confirmedSelection = sessionManagerVM?.didConfirmSelection == true
          let jumpingToAttention = sessionManagerVM?.didConfirmAttentionSelection == true
          sessionManagerVM = nil
          guard !jumpingToAttention else { return }
          // The session manager's NSTextField holds first responder while
          // open; without an explicit hand-back AppKit leaves the text
          // field as first responder even after SwiftUI tears the overlay
          // down. The Edit menu's default Cmd-X → Cut shortcut then wins
          // over our "Window Mode" equivalent (both bound to Cmd-X), so
          // window mode appears to ignore the shortcut until something
          // else forces focus back to the terminal.
          windowsStore.restoreFocusAfterSessionPicker(in: state, confirmedSelection: confirmedSelection)
        }
      }
      .onChange(of: state.sidebarVisible) { _, _ in
        resolveOverrideIfMatched()
      }
      .onChange(of: state.activeSession?.tabs.count) { _, _ in
        resolveOverrideIfMatched()
      }
  }

  @ViewBuilder
  private var mainContent: some View {
    let tabBarShouldShow = shouldShowTabBar()
    HStack(spacing: 0) {
      if state.sidebarVisible {
        HStack(spacing: 0) {
          SidebarView(
            state: state,
            windowsStore: windowsStore,
            width: windowsStore.replica != nil ? $daemonSidebarWidth : Binding(
              get: { CGFloat(sidebarWidth) },
              set: { sidebarWidth = Double($0) }
            ),
            titleBarStyle: configStore.config.ui.titleBarStyle,
            tabBarVisible: tabBarShouldShow)
          Divider()
        }
        .transition(.move(edge: .leading))
      }

      Group {
        if let session = state.activeSession,
          let tab = session.activeTab
        {
          VStack(spacing: 0) {
            if tabBarShouldShow {
              VStack(spacing: 0) {
                TabBarView(
                  session: session,
                  acceptsRename: { windowsStore.isActiveTerminalWindow(state: state) },
                  leadingInset:
                    (configStore.config.ui.titleBarStyle.hasTrafficLights && !state.sidebarVisible) ? 72 : 0
                )
                Divider()
              }
              .transition(.move(edge: .top).combined(with: .opacity))
            }
            let joinPickTabNames = session.tabs
              .filter { $0.id != tab.id }
              .map { $0.displayTitle }
            ZStack(alignment: .bottom) {
              if let zoomedPane = tab.zoomedPane {
                PaneView(
                  pane: zoomedPane,
                  isActive: windowsStore.replica == nil || session.activePopup == nil,
                  isWindowModeActive: tab.isWindowModeActive,
                  isZoomed: true,
                  copyModeState: (zoomedPane.id == tab.activePane?.id) ? zoomedPane.copyModeState : nil,
                  windowModeState: tab.windowModeState,
                  joinPickTabNames: joinPickTabNames,
                  paneCount: tab.panes.count,
                  // `[weak zoomedPane]` — see `PaneLayoutView` for the
                  // full cycle. Same closure-on-NSView retention path
                  // exists here for the zoomed pane.
                  onClose: { [weak zoomedPane] in
                    if let zoomedPane { closePane(zoomedPane) }
                  },
                  onSelect: {}
                )
              } else {
                PaneLayoutView(
                  node: tab.layout.root,
                  tab: tab,
                  activePane: windowsStore.replica == nil || session.activePopup == nil ? tab.activePane : nil,
                  isWindowModeActive: tab.isWindowModeActive,
                  windowModeState: tab.windowModeState,
                  joinPickTabNames: joinPickTabNames,
                  paneCount: tab.panes.count,
                  borderColor: configStore.config.ui.paneBorderColor,
                  borderWidth: CGFloat(configStore.config.ui.paneBorderWidth),
                  onClosePane: { pane in closePane(pane) },
                  onSelectPane: { pane in
                    if windowsStore.replica != nil { tab.focusPane(pane) }
                    else { tab.activePane = pane }
                  },
                  onResizeBetween: { aRep, bRep, delta in
                    if let replica = windowsStore.replica {
                      replica.enqueue(.resizeDivider(aRep.identity, bRep.identity, delta: delta))
                    } else {
                      tab.layout.resizeSplit(between: aRep, and: bRep, delta: delta)
                    }
                  }
                )
              }
              if tab.windowModeState != .inactive {
                // Join-pick is part of the workflow (numbers select targets),
                // so it stays visible even when the user hid the normal hints.
                let hidden = tab.windowModeHintsHidden && tab.windowModeState != .joinPick
                if !hidden {
                  let dodgeUp = windowToastDodgeUp(activePane: tab.activePane)
                  WindowModeHints(
                    isJoinPick: tab.windowModeState == .joinPick,
                    tabNames: joinPickTabNames,
                    paneCount: tab.panes.count
                  )
                  .padding(6)
                  .frame(maxWidth: .infinity, maxHeight: .infinity,
                         alignment: dodgeUp ? .top : .bottom)
                  .allowsHitTesting(false)
                  .animation(.easeInOut(duration: 0.18), value: dodgeUp)
                }
              }
            }
          }
          .animation(.easeInOut(duration: 0.15), value: tabBarShouldShow)
        } else {
          VStack(spacing: 12) {
            Text("No active session")
              .font(.title2)
              .foregroundStyle(.secondary)
            Text("Press ⌘J to open or create a session")
              .foregroundStyle(.tertiary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    // (NSWindow registration handled in WindowRootView via WindowAccessor)
    .onAppear {
      if ctrlNavMonitor == nil {
        installCtrlNavMonitor()
      }
      if shortcutMonitor == nil {
        installShortcutMonitor()
      }
      if copyModeMonitor == nil {
        installCopyModeMonitor()
      }
      if hintModifierMonitor == nil {
        installHintModifierMonitor()
      }
    }
    .onDisappear {
      DebugLog.shared.log(
        "view",
        "ContentView.onDisappear fired; scheduling stale-window sweep")
      DispatchQueue.main.async { [windowsStore] in
        guard windowsStore.replica == nil else { return }
        for tracked in windowsStore.trackedNSWindows {
          guard let window = tracked.window, !window.isVisible else { continue }
          DebugLog.shared.log(
            "view",
            "onDisappear sweep: unregistering invisible id=\(tracked.id) num=\(window.windowNumber)"
          )
          windowsStore.unregisterNSWindow(window)
        }
      }
      removeKeyMonitor()
      removeWindowModeMonitor()
      removeCopyModeMonitor()
      removeHintModifierMonitor()
      removeCtrlNavMonitor()
      removeShortcutMonitor()
      state.activeSession?.activeTab?.windowModeState = .inactive
      if state.activeSession?.activeTab?.isCopyModeActive == true {
        exitCopyMode()
      }
      showingSessionManager = false
    }
  }

  @ViewBuilder
  private var sessionManagerOverlay: some View {
    if showingSessionManager, let vm = sessionManagerVM {
      Color.black.opacity(0.3)
        .ignoresSafeArea()
        .onTapGesture { showingSessionManager = false }

      SessionManagerView(
        vm: vm,
        isPresented: $showingSessionManager
      )
      .id(ObjectIdentifier(vm))
    }
  }

  @ViewBuilder
  private var directoryPickerOverlay: some View {
    if let vm = directoryPickerVM, let targetID = reparentTargetSessionID,
       let session = state.sessions.first(where: { $0.id == targetID })
    {
      Color.black.opacity(0.3)
        .ignoresSafeArea()
        .onTapGesture { dismissDirectoryPicker() }

      DirectoryPickerView(
        vm: vm,
        title: "REPARENT SESSION · \(session.sidebarLabel)",
        isPresented: Binding(
          get: { directoryPickerVM != nil },
          set: { isPresented in if !isPresented { dismissDirectoryPicker() } }
        ),
        onConfirm: { url in
          session.setDirectory(url)
        }
      )
      .onAppear { installDirectoryPickerMonitor(vm: vm, session: session) }
      .onDisappear { removeDirectoryPickerMonitor() }
    }
  }

  private func dismissDirectoryPicker(restoreFocus: Bool = true) {
    directoryPickerVM = nil
    reparentTargetSessionID = nil
    removeDirectoryPickerMonitor()
    if restoreFocus { returnFocusToActivePane() }
  }

  private func installDirectoryPickerMonitor(vm: DirectoryPickerViewModel, session: MisttySession) {
    directoryPickerMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      switch event.keyCode {
      case 53:  // Escape
        dismissDirectoryPicker()
        return nil
      case 36:  // Return
        if let url = vm.confirmSelection() {
          session.setDirectory(url)
        }
        dismissDirectoryPicker()
        return nil
      case 126:  // Up
        vm.moveUp()
        return nil
      case 125:  // Down
        vm.moveDown()
        return nil
      default:
        break
      }
      if event.modifierFlags.contains(.control) {
        if event.charactersIgnoringModifiers == "j" { vm.moveDown(); return nil }
        if event.charactersIgnoringModifiers == "k" { vm.moveUp(); return nil }
      }
      return event
    }
  }

  private func removeDirectoryPickerMonitor() {
    if let monitor = directoryPickerMonitor {
      NSEvent.removeMonitor(monitor)
      directoryPickerMonitor = nil
    }
  }

  @ViewBuilder
  private var popupOverlay: some View {
    if let session = state.activeSession,
      let popup = session.activePopup,
      popup.isVisible
    {
      // Full-screen backdrop sits at this level (above the popup
      // chrome's frame) so its rectangle never has visible corners
      // adjacent to the popup. Previously the backdrop lived inside
      // PopupOverlayView and was sized to the popup frame; the user
      // saw the backdrop's sharp 90° corners around the rounded
      // chrome and read those as "sharp corners on the popup".
      ZStack {
        Color.black.opacity(0.4)
          .ignoresSafeArea()
          .onTapGesture {
            session.hideActivePopup()
            returnFocusToActivePane()
          }
        GeometryReader { geometry in
          PopupOverlayView(
            popup: popup,
            onClose: {
              session.closePopup(popup)
              returnFocusToActivePane()
            }
          )
          .frame(
            width: geometry.size.width * popup.definition.width,
            height: geometry.size.height * popup.definition.height
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  /// Evaluates the configured `tab_bar_mode` rule against the current
  /// sidebar visibility and active session's tab count. Does not consider
  /// any user override — use this as the input to `TabBarVisibilityOverride`.
  /// Falls back to a tab count of 1 when no session is active.
  private func configuredTabBarShow() -> Bool {
    let tabCount = state.activeSession?.tabs.count ?? 1
    return configStore.config.ui.tabBarMode.shouldShow(
      sidebarVisible: state.sidebarVisible, tabCount: tabCount)
  }

  private func shouldShowTabBar() -> Bool {
    tabBarOverride.effectiveShow(configuredShow: configuredTabBarShow())
  }

  /// Clear the override when the configured rule would produce the same
  /// visibility we're already forcing — i.e. the override has become
  /// redundant. Called from `.onChange` on its inputs.
  private func resolveOverrideIfMatched() {
    guard tabBarOverride != .auto else { return }
    let configured = configuredTabBarShow()
    if tabBarOverride.effectiveShow(configuredShow: configured) == configured {
      tabBarOverride = .auto
    }
  }

  private func splitPane(direction: SplitDirection, inheritSsh: Bool) {
    guard let session = state.activeSession,
      let tab = session.activeTab
    else { return }
    if windowsStore.replica != nil {
      tab.splitActivePane(direction: direction, inheritSSH: inheritSsh)
    } else if inheritSsh, let sshCommand = session.sshCommand {
      let pane = MisttyPane(id: tab.paneIDGenerator())
      pane.directory = session.directory
      pane.command = sshCommand
      tab.addExistingPane(pane, direction: direction)
    } else {
      tab.splitActivePane(direction: direction)
    }
  }

  private func addTab(inheritSsh: Bool) {
    guard let session = state.activeSession else { return }
    if inheritSsh, let sshCommand = session.sshCommand {
      session.addTab(exec: sshCommand)
    } else {
      session.addTab()
    }
  }

  private func closePane(_ pane: MisttyPane) {
    guard let session = state.activeSession,
      let tab = session.activeTab
    else { return }
    closePaneInTab(pane, tab: tab, session: session)
  }

  private func returnFocusToActivePane() {
    if windowsStore.replica != nil && state.activeSession?.activePopup != nil { return }
    state.activeSession?.activeTab?.activePane?.focusKeyboardInput()
  }

  private func closePaneInTab(_ pane: MisttyPane, tab: MisttyTab, session: MisttySession) {
    tab.closePane(pane)
    if tab.panes.isEmpty {
      session.closeTab(tab)
      if session.tabs.isEmpty {
        state.closeSession(session)
      }
    }
    // A closed tab may have carried a background bell — recompute so the
    // dock badge doesn't linger above the remaining tab count.
    windowsStore.updateDockBadge()
  }

  // MARK: - Notification Handlers

  private func handlePopupToggle(name: String) {
    guard let session = state.activeSession else { return }
    let config = MisttyConfig.load()
    guard let definition = config.popups.first(where: { $0.name == name }) else { return }
    session.togglePopup(definition: definition)
    guard windowsStore.replica == nil else { return }
    if let popup = session.activePopup, popup.isVisible {
      popup.pane.focusKeyboardInput()
    }
  }

  private func handleClosePane() {
    // Dismiss the session manager overlay first; otherwise Cmd-W would
    // close a pane sitting behind the overlay.
    if showingSessionManager {
      showingSessionManager = false
      return
    }
    if let session = state.activeSession,
      let popup = session.activePopup,
      popup.isVisible
    {
      session.closePopup(popup)
      returnFocusToActivePane()
      return
    }
    guard let tab = state.activeSession?.activeTab,
      let pane = tab.activePane
    else {
      // Empty window (no active session/tab/pane): Cmd+W closes the window
      // itself rather than no-op'ing. Without this, an empty window can
      // only be closed via the menu bar's red traffic light.
      let tracked = windowsStore.trackedNSWindows.first { $0.state?.id == state.id }
      if windowsStore.replica != nil { tracked?.window?.performClose(nil) }
      else { tracked?.window?.close() }
      return
    }
    closePane(pane)
  }

  private func handleWindowMode() {
    guard let tab = state.activeSession?.activeTab else { return }
    if tab.isWindowModeActive {
      tab.windowModeState = .inactive
      removeWindowModeMonitor()
    } else {
      tab.windowModeState = .normal
      tab.windowModeHintsHidden = false
      tab.windowModePendingG = false
      installWindowModeMonitor()
    }
  }

  private func handleCopyMode() {
    guard let tab = state.activeSession?.activeTab else { return }
    if tab.isCopyModeActive {
      exitCopyMode()
    } else {
      enterCopyMode()
    }
  }

  private func handleYankHints(action: HintAction = .copy) {
    if state.activeSession?.activeTab?.copyModeState?.isHinting == true { return }
    guard let tab = state.activeSession?.activeTab else { return }
    if !tab.isCopyModeActive {
      enterCopyMode()
    }
    guard var copyState = state.activeSession?.activeTab?.copyModeState else { return }
    let config = MisttyConfig.load()
    copyState.applyHintEntry(
      action: action,
      source: .patterns,
      uppercaseAction: config.copyModeHints.uppercaseAction,
      alphabet: config.copyModeHints.alphabet,
      // Cursor's whole point is "land at a label, then keep working in
      // copy mode" — kicking the user out on Escape would defeat that.
      // Copy/open finish by yanking or opening anyway, so the old
      // exit-on-cancel behaviour stays for those.
      enteredDirectly: action != .cursor
    )
    if let pane = state.activeSession?.activeTab?.activePane {
      copyModeController.populateHintMatches(
        &copyState, source: .patterns, reader: pane.surfaceView)
    }
    state.activeSession?.activeTab?.copyModeState = copyState
  }

  private func handleCloseTab() {
    if showingSessionManager {
      showingSessionManager = false
      return
    }
    guard let session = state.activeSession,
      let tab = session.activeTab
    else { return }
    session.closeTab(tab)
    if session.tabs.isEmpty {
      state.closeSession(session)
    }
    windowsStore.updateDockBadge()
  }

  private func handleSetTitle(_ notification: Notification) {
    guard windowsStore.replica == nil else { return }
    guard let paneID = notification.userInfo?["paneID"] as? Int,
      let raw = notification.userInfo?["title"] as? String,
      let title = TerminalTitle.sanitized(raw)
    else { return }
    guard let resolved = windowsStore.pane(byId: paneID) else { return }
    resolved.pane.processTitle = title
    resolved.tab.title = title
  }

  private func handlePwd(_ notification: Notification) {
    guard windowsStore.replica == nil else { return }
    guard let paneID = notification.userInfo?["paneID"] as? Int,
      let pwd = notification.userInfo?["pwd"] as? String,
      !pwd.isEmpty
    else { return }
    let url = URL(fileURLWithPath: pwd, isDirectory: true)
    guard let resolved = windowsStore.pane(byId: paneID) else { return }
    resolved.pane.currentWorkingDirectory = url
  }

  private func handleRingBell(_ notification: Notification) {
    guard windowsStore.replica == nil else { return }
    guard let paneID = notification.userInfo?["paneID"] as? Int,
      let resolved = windowsStore.pane(byId: paneID)
    else { return }
    // The user is "looking at" the bell-ringing pane only when the app is
    // frontmost AND its window is the focused terminal window AND its
    // session is that window's active session AND its tab is that
    // session's active tab. If any of those is false, mark hasBell so the
    // dock badge surfaces. Crucially: when the app is backgrounded
    // (cmd-tabbed away), every bell counts toward the badge regardless
    // of which tab is "active" — the user can't see any of it.
    let isLookingAtPane = isUserViewingTab(
      appActive: NSApp.isActive,
      windowActive: windowsStore.activeWindow?.id == resolved.window.id,
      sessionActive: resolved.window.activeSession?.id == resolved.session.id,
      tabActive: resolved.session.activeTab?.id == resolved.tab.id)
    if !isLookingAtPane {
      resolved.tab.hasBell = true
    }
    windowsStore.updateDockBadge()
    // Bounce the dock icon once when the bell rings while Mistty is in
    // the background. .informationalRequest bounces once and stops; the
    // call is a no-op when the app is already frontmost so the explicit
    // isActive guard is just for intent.
    if !NSApp.isActive {
      NSApp.requestUserAttention(.informationalRequest)
    }
  }

  private func handleCloseSurface(_ notification: Notification) {
    guard windowsStore.replica == nil else { return }
    guard let paneID = notification.userInfo?["paneID"] as? Int else { return }
    // Check if this is a popup pane. Always fully close — the `close_on_exit`
    // flag only controls whether ghostty keeps the pane open to show "press
    // any key to close" after the process exits. Once the surface actually
    // closes (process exit OR the user dismisses the wait prompt), the pane
    // is dead and reactivating the popup must spawn a fresh one; otherwise
    // the stale "press any key" output sticks around.
    if let resolved = windowsStore.popup(byPaneId: paneID) {
      resolved.session.closePopup(resolved.popup)
      returnFocusToActivePane()
      return
    }
    // Find and close the pane whose shell exited
    if let resolved = windowsStore.pane(byId: paneID) {
      closePaneInTab(resolved.pane, tab: resolved.tab, session: resolved.session)
    }
  }

  // MARK: - Key Monitors

  private func installKeyMonitor(vm: SessionManagerViewModel) {
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      switch event.keyCode {
      case 53:  // Escape
        showingSessionManager = false
        return nil
      case 36:  // Return
        vm.confirmSelection(modifierFlags: event.modifierFlags) {
          showingSessionManager = false
        }
        return nil
      case 126:  // Up arrow
        vm.moveUp()
        return nil
      case 125:  // Down arrow
        vm.moveDown()
        return nil
      default:
        break
      }

      if event.modifierFlags.contains(.control) {
        if event.charactersIgnoringModifiers == "j" {
          vm.moveDown()
          return nil
        } else if event.charactersIgnoringModifiers == "k" {
          vm.moveUp()
          return nil
        }
      }

      return event
    }
  }

  private func removeKeyMonitor() {
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
  }

  private func installWindowModeMonitor() {
    if state.activeSession?.activeTab?.isCopyModeActive == true {
      exitCopyMode()
    }
    windowModeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      // Join-pick mode: number keys select target tab
      if self.state.activeSession?.activeTab?.windowModeState == .joinPick {
        if event.keyCode == 53 {  // Escape — back to normal window mode
          self.state.activeSession?.activeTab?.windowModeState = .normal
          return nil
        }
        if let chars = event.characters, let num = Int(chars), num >= 1, num <= 9 {
          self.joinPaneToTab(targetIndex: num - 1)
          return nil
        }
        return nil  // Consume all other keys in join-pick mode
      }

      // `gh` chord toggles the hint toast. Any other key after `g` falls
      // through to the normal handlers below (and clears the pending state).
      if let tab = self.state.activeSession?.activeTab {
        if tab.windowModePendingG {
          tab.windowModePendingG = false
          if event.keyCode == 4 {  // h
            tab.windowModeHintsHidden.toggle()
            return nil
          }
          // fall through with the second key
        } else if event.keyCode == 5 {  // g
          tab.windowModePendingG = true
          return nil
        }
      }

      // Cmd+Arrow resize: 5 cells, Cmd+Shift+Arrow resize: 1 cell.
      // Sign matches existing semantics — divider moves right/down on
      // positive cells (pane A grows).
      if event.modifierFlags.contains(.command) {
        let cells = event.modifierFlags.contains(.shift) ? 1 : 5
        switch event.keyCode {
        case 123:  // Left
          self.resizeActivePaneCells(-cells, along: .horizontal)
          return nil
        case 124:  // Right
          self.resizeActivePaneCells(cells, along: .horizontal)
          return nil
        case 126:  // Up
          self.resizeActivePaneCells(-cells, along: .vertical)
          return nil
        case 125:  // Down
          self.resizeActivePaneCells(cells, along: .vertical)
          return nil
        default: break
        }
      }

      switch event.keyCode {
      case 53:  // Escape — exit window mode
        self.state.activeSession?.activeTab?.windowModeState = .inactive
        self.removeWindowModeMonitor()
        return nil
      case 123:  // Left arrow
        self.swapActivePane(.left)
        return nil
      case 124:  // Right arrow
        self.swapActivePane(.right)
        return nil
      case 126:  // Up arrow
        self.swapActivePane(.up)
        return nil
      case 125:  // Down arrow
        self.swapActivePane(.down)
        return nil
      case 4:  // h — focus left (no swap)
        self.focusAdjacentPane(.left)
        return nil
      case 38:  // j — focus down (no swap)
        self.focusAdjacentPane(.down)
        return nil
      case 40:  // k — focus up (no swap)
        self.focusAdjacentPane(.up)
        return nil
      case 37:  // l — focus right (no swap)
        self.focusAdjacentPane(.right)
        return nil
      case 6:  // z — zoom toggle; exit window mode once zoom is committed
        self.toggleZoom()
        self.state.activeSession?.activeTab?.windowModeState = .inactive
        self.removeWindowModeMonitor()
        return nil
      case 11:  // b — break pane to new tab
        self.breakPaneToTab()
        return nil
      case 15:  // r — rotate split direction
        self.rotateActivePane()
        return nil
      case 46:  // m — join pane to tab
        guard let tab = self.state.activeSession?.activeTab else { return nil }
        tab.windowModeState = .joinPick
        return nil
      case 18, 19, 20, 21, 23:  // 1-5: standard layouts — stay so resize/swap follow-ups work
        if let tab = self.state.activeSession?.activeTab, tab.panes.count >= 2 {
          let standardLayout: StandardLayout =
            switch event.keyCode {
            case 18: .evenHorizontal
            case 19: .evenVertical
            case 20: .mainHorizontal
            case 21: .mainVertical
            case 23: .tiled
            default: .evenHorizontal
            }
          tab.applyStandardLayout(standardLayout)
        }
        return nil
      default:
        return event
      }
    }
  }

  private func joinPaneToTab(targetIndex: Int) {
    guard let session = state.activeSession,
      let sourceTab = session.activeTab,
      let pane = sourceTab.activePane
    else { return }
    let targetTabs = session.tabs.filter { $0.id != sourceTab.id }
    guard targetIndex < targetTabs.count else { return }
    let targetTab = targetTabs[targetIndex]

    // Exit window mode before modifying tabs
    sourceTab.windowModeState = .inactive
    removeWindowModeMonitor()

    if let replica = windowsStore.replica {
      replica.enqueue(.movePane(pane.identity, toTab: targetTab.id, direction: .horizontal))
      return
    }
    sourceTab.detachPane(pane)
    if sourceTab.panes.isEmpty { session.closeTab(sourceTab) }
    targetTab.addExistingPane(pane, direction: .horizontal)
    session.activeTab = targetTab
  }

  private func breakPaneToTab() {
    guard let session = state.activeSession,
      let tab = session.activeTab,
      let pane = tab.activePane,
      tab.panes.count > 1
    else { return }  // Don't break if it's the only pane

    tab.windowModeState = .inactive
    removeWindowModeMonitor()

    if let replica = windowsStore.replica { replica.enqueue(.breakPane(pane.identity)); return }
    tab.detachPane(pane)
    if tab.panes.isEmpty { session.closeTab(tab) }
    session.addTabWithPane(pane)
  }

  private func toggleZoom() {
    guard let tab = state.activeSession?.activeTab else { return }
    if let replica = windowsStore.replica {
      if let pane = tab.activePane { replica.enqueue(.toggleZoom(pane.identity)) }
      return
    }
    if tab.zoomedPane != nil {
      tab.zoomedPane = nil
    } else {
      tab.zoomedPane = tab.activePane
    }
  }

  private func swapActivePane(_ direction: NavigationDirection) {
    guard let tab = state.activeSession?.activeTab,
      let current = tab.activePane
    else { return }
    if let replica = windowsStore.replica { replica.enqueue(.swap(current.identity, direction)); return }
    tab.layout.swapPane(current, direction: direction)
  }

  private func focusAdjacentPane(_ direction: NavigationDirection) {
    guard let tab = state.activeSession?.activeTab,
      let current = tab.activePane,
      let targetID = tab.layout.adjacentPaneID(from: current, direction: direction),
      let target = tab.pane(byID: targetID)
    else { return }
    tab.focusPane(target)
  }

  private func rotateActivePane() {
    guard let tab = state.activeSession?.activeTab,
      let pane = tab.activePane
    else { return }
    if let replica = windowsStore.replica { replica.enqueue(.rotate(pane.identity)); return }
    tab.layout.rotateDirection(containing: pane)
  }

  /// Decide whether the window-mode toast should sit at the top edge instead
  /// of its default bottom-center home. Flip to the top when the active
  /// pane's terminal cursor is in the lower portion of its viewport — that's
  /// where prompt output and freshly typed commands live, so a bottom toast
  /// would otherwise cover them.
  private func windowToastDodgeUp(activePane: MisttyPane?) -> Bool {
    guard let surface = activePane?.surfaceViewIfLoaded,
      let pos = surface.cursorPosition(),
      let size = surface.viewportGridSize()
    else { return false }
    return pos.row >= size.rows - max(2, size.rows / 4)
  }

  /// Resize the split containing the active pane by a row/column count.
  /// Falls back to a ratio-based resize (5% / 1%) if cell metrics aren't
  /// available yet (e.g. before the surface has measured its cell size).
  private func resizeActivePaneCells(_ cells: Int, along direction: SplitDirection) {
    guard let tab = state.activeSession?.activeTab,
      let pane = tab.activePane
    else { return }
    if let replica = windowsStore.replica {
      replica.enqueue(.resizeCells(pane.identity, cells: cells, along: direction))
      return
    }
    let surfaceView = pane.surfaceView
    let paneBounds = surfaceView.bounds
    guard let metrics = surfaceView.gridMetrics(),
      let unit = tab.layout.unitRect(of: pane),
      unit.width > 0, unit.height > 0,
      paneBounds.width > 0, paneBounds.height > 0
    else {
      // Fallback: approximate ratio per cell (tab has 80 cols / 24 rows)
      let approxCells = CGFloat(abs(cells))
      let ratio: CGFloat = direction == .horizontal ? approxCells / 80.0 : approxCells / 24.0
      let delta: CGFloat = (cells < 0 ? -ratio : ratio)
      tab.layout.resizeSplit(containing: pane, delta: delta, along: direction)
      return
    }
    let tabSize: CGFloat =
      direction == .horizontal ? paneBounds.width / unit.width : paneBounds.height / unit.height
    let cellSize: CGFloat = direction == .horizontal ? metrics.cellWidth : metrics.cellHeight
    tab.layout.resizeSplit(
      containing: pane, cells: cells, along: direction, cellSize: cellSize, tabSize: tabSize)
  }

  private func removeWindowModeMonitor() {
    if let monitor = windowModeMonitor {
      NSEvent.removeMonitor(monitor)
      windowModeMonitor = nil
    }
  }

  // MARK: - Copy Mode

  private func enterCopyMode() {
    guard let tab = state.activeSession?.activeTab,
      let activePane = tab.activePane
    else { return }
    if tab.isWindowModeActive {
      tab.windowModeState = .inactive
      removeWindowModeMonitor()
    }
    activePane.surfaceView.returnToPromptTask = nil
    activePane.copyModeState = copyModeController.makeInitialState(
      reader: activePane.surfaceView)
  }

  private func exitCopyMode() {
    // Scroll back to the live area on the focused pane (the only pane whose
    // copy mode is "active" right now). Other panes that have stored copy
    // mode state keep their scroll position until the user navigates back
    // to them and exits there too.
    guard let active = state.activeSession?.activeTab?.activePane,
      let copy = active.copyModeState else { return }
    active.copyModeState = nil
    let view = active.surfaceView
    view.returnToPromptTask = copyModeController.scrollToBottom(reader: view, after: copy) {
      [weak active, state, windowsStore] in
      guard let active else { return false }
      return state.activeSession?.activeTab?.activePane === active
        && windowsStore.isActiveTerminalWindow(state: state)
    }
  }

  /// Tracks the physical shift key while hint mode is active so the toast
  /// can preview the swapped action (uppercase_action) before the user
  /// types a label. Doesn't affect `executeHint`'s action selection — that
  /// still keys off the typed letter's case.
  private func installHintModifierMonitor() {
    hintModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
      [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      guard let pane = state.activeSession?.activeTab?.activePane,
            var copyState = pane.copyModeState,
            copyState.isHinting,
            var hint = copyState.hint
      else { return event }
      let shiftHeld = event.modifierFlags.contains(.shift)
      if hint.shiftHeld != shiftHeld {
        hint.shiftHeld = shiftHeld
        copyState.hint = hint
        pane.copyModeState = copyState
      }
      return event
    }
  }

  private func removeHintModifierMonitor() {
    if let monitor = hintModifierMonitor {
      NSEvent.removeMonitor(monitor)
      hintModifierMonitor = nil
    }
  }

  /// Sync `hint.shiftHeld` to the live OS modifier state. Used on
  /// app-activation transitions where the local flagsChanged monitor
  /// would have missed a shift release that happened in the background.
  private func reconcileHintShiftHeld() {
    guard let pane = state.activeSession?.activeTab?.activePane,
          var copyState = pane.copyModeState,
          copyState.isHinting,
          var hint = copyState.hint
    else { return }
    let shiftHeld = NSEvent.modifierFlags.contains(.shift)
    if hint.shiftHeld != shiftHeld {
      hint.shiftHeld = shiftHeld
      copyState.hint = hint
      pane.copyModeState = copyState
    }
  }

  private func clearHintShiftHeld() {
    guard let pane = state.activeSession?.activeTab?.activePane,
          var copyState = pane.copyModeState,
          copyState.isHinting,
          var hint = copyState.hint,
          hint.shiftHeld
    else { return }
    hint.shiftHeld = false
    copyState.hint = hint
    pane.copyModeState = copyState
  }

  private func installCopyModeMonitor() {
    copyModeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      // The monitor stays installed for ContentView's lifetime; it only
      // consumes keys when the focused pane is in copy mode. Other panes —
      // including ones with their own stored copy-mode state that the user
      // navigated away from — see keys pass through to the terminal.
      guard let tab = self.state.activeSession?.activeTab,
        let active = tab.activePane,
        var copyState = active.copyModeState
      else { return event }

      // Extract key from charactersIgnoringModifiers for correct Ctrl-v
      // handling. The Cmd-passthrough and Ctrl-hjkl-passthrough checks now
      // live in CopyModeController.handleKey.
      guard let keyStr = event.charactersIgnoringModifiers, let key = keyStr.first else {
        return event
      }

      // Resolve config once per keystroke (MisttyConfig.current is the cached
      // value MisttyConfig.load() also returns — no disk read).
      let cfg = MisttyConfig.current
      let config = CopyModeController.Config(
        scrolloff: cfg.copyModeScrolloff,
        hintAlphabet: cfg.copyModeHints.alphabet,
        hintUppercaseAction: cfg.copyModeHints.uppercaseAction)

      switch self.copyModeController.handleKey(
        key: key, keyStr: keyStr, keyCode: event.keyCode,
        modifiers: event.modifierFlags, isRepeat: event.isARepeat, state: &copyState,
        config: config, reader: active.surfaceView)
      {
      case .passThrough:
        if let pending = copyState.pendingRedraw, pending.remainingJumpPages > 0 {
          copyState.pendingRedraw?.remainingJumpPages = 0
          active.copyModeState = copyState
        }
        return event
      case .exit:
        self.exitCopyMode()
        return nil
      case .consume:
        active.copyModeState = copyState
        return nil
      case .awaitRedraw:
        active.copyModeState = copyState
        self.resumeCopyModeAfterRedraw(on: active, config: config)
        return nil
      }
    }
  }

  private func resumeCopyModeAfterRedraw(on pane: MisttyPane, config: CopyModeController.Config) {
    guard let pending = pane.copyModeState?.pendingRedraw else { return }
    Task { @MainActor [weak pane] in
      guard let pane, let view = pane.surfaceViewIfLoaded else { return }
      await copyModeController.waitForRedraw(after: pending.before, reader: view)
      guard var copy = pane.copyModeState, copy.pendingRedraw?.id == pending.id else { return }
      if state.activeSession?.activeTab?.activePane !== pane
        || !windowsStore.isActiveTerminalWindow(state: state)
      {
        copy.pendingRedraw?.keys.removeAll()
        copy.pendingRedraw?.retryRows = nil
        copy.pendingRedraw?.remainingJumpPages = 0
      }
      let result = copyModeController.finishRedraw(state: &copy, config: config, reader: view)
      pane.copyModeState = copy
      switch result {
      case .awaitRedraw: resumeCopyModeAfterRedraw(on: pane, config: config)
      case .exit: exitCopyMode()
      case .consume, .passThrough: break
      }
    }
  }

  private func removeCopyModeMonitor() {
    if let monitor = copyModeMonitor {
      NSEvent.removeMonitor(monitor)
      copyModeMonitor = nil
    }
  }

  // MARK: - Ctrl Nav Monitor

  private func installCtrlNavMonitor() {
    ctrlNavMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [windowsStore, state] event in
      guard windowsStore.isActiveTerminalWindow(state: state) else { return event }
      guard event.modifierFlags.contains(.control),
        let chars = event.charactersIgnoringModifiers?.lowercased()
      else { return event }

      let direction: NavigationDirection
      switch chars {
      case "h": direction = .left
      case "j": direction = .down
      case "k": direction = .up
      case "l": direction = .right
      default: return event
      }

      // Don't intercept if session manager or window mode is active.
      // Copy mode INTENTIONALLY allows pane navigation: each pane carries
      // its own copy-mode state, so the user can scroll back in pane A,
      // focus elsewhere to do work, then come back to pane A and pick up
      // where they left off.
      guard !self.showingSessionManager,
        self.state.activeSession?.activeTab?.isWindowModeActive != true
      else { return event }

      guard let tab = self.state.activeSession?.activeTab,
        let pane = tab.activePane
      else { return event }

      // If running neovim locally, let the keypress through for smart-splits.
      // Over ssh/et/mosh the OSC title can read "nvim" even though we can't
      // know whether the remote has vim-tmux-navigator wired up, so we'd
      // rather keep local pane navigation working there.
      if pane.isRunningNeovim && !pane.isInRemoteShell { return event }

      // Navigate between MistTY panes — only consume if navigation succeeds
      if let targetID = tab.layout.adjacentPaneID(from: pane, direction: direction),
        let target = tab.pane(byID: targetID)
      {
        tab.focusPane(target)
        return nil  // Consume the event
      }
      return event  // No adjacent pane, pass through to terminal
    }
  }

  private func removeCtrlNavMonitor() {
    if let monitor = ctrlNavMonitor {
      NSEvent.removeMonitor(monitor)
      ctrlNavMonitor = nil
    }
  }

  // MARK: - Shortcut Monitor

  private func installShortcutMonitor() {
    let context = ShortcutMonitor.Context(
      isTerminalWindowKey: { [windowsStore, state] in
        windowsStore.isActiveTerminalWindow(state: state)
          && windowsStore.isTerminalWindowKey()
      },
      firstResponderIsTextField: {
        guard let window = NSApp.keyWindow else { return false }
        let responder = window.firstResponder
        // Classic AppKit path: field editor is an NSTextView (subclass of NSText).
        if responder is NSText { return true }
        // Something in the responder chain claims to handle cut:.
        if NSApp.target(forAction: #selector(NSText.cut(_:))) != nil { return true }
        // Walk the responder chain looking for any text-editing class. SwiftUI's
        // TextField wrapper class names change across macOS releases; pattern-match
        // on the type name to catch SwiftUI's private types too.
        var cursor: NSResponder? = responder
        while let r = cursor {
          let name = String(describing: type(of: r))
          if name.contains("TextField")
            || name.contains("TextView")
            || name.contains("TextEditor")
          {
            return true
          }
          cursor = r.nextResponder
        }
        return false
      },
      inModalMode: { [state] in
        let activeTab = state.activeSession?.activeTab
        return showingSessionManager
          || activeTab?.isWindowModeActive == true
          || activeTab?.isCopyModeActive == true
      }
    )
    let monitor = ShortcutMonitor(config: MisttyConfig.current.shortcuts, context: context)
    monitor.install()
    shortcutMonitor = monitor
  }

  private func removeShortcutMonitor() {
    shortcutMonitor?.uninstall()
    shortcutMonitor = nil
  }

}
