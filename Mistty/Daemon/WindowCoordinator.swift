import AppKit
import MisttyShared
import SwiftUI

@MainActor
final class WindowCoordinator: NSObject, NSWindowDelegate {
  let replica: WorkspaceReplica
  let store: WindowsStore
  let commandRouter: WindowCommandRouter
  let config: ConfigStore
  private let present: (NSWindow, Bool) -> Void
  private var windows: [Int: NSWindow] = [:]
  private var reconciling = false
  private var quitting = false
  private var selectedWindowID: Int?
  private var pendingClose = Set<Int>()
  private weak var client: DaemonClient?
  private var cascade = NSPoint.zero

  init(replica: WorkspaceReplica, config: ConfigStore, present: @escaping (NSWindow, Bool) -> Void = {
    if $1 { $0.makeKeyAndOrderFront(nil) } else { $0.orderFront(nil) }
  }) {
    self.replica = replica
    self.config = config
    self.present = present
    store = WindowsStore(replica: replica)
    commandRouter = WindowCommandRouter(windowsStore: store)
    super.init()
    replica.onChange = { [weak self] in self?.reconcile($0) }
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(updateVisibility), name: NSApplication.didHideNotification, object: nil)
    center.addObserver(self, selector: #selector(updateVisibility), name: NSApplication.didUnhideNotification, object: nil)
    center.addObserver(self, selector: #selector(reopen), name: .misttyReopenClosedWindow, object: nil)
    center.addObserver(self, selector: #selector(toggleSidebar), name: .misttyToggleSidebar, object: nil)
    center.addObserver(self, selector: #selector(closeWindow), name: .misttyCloseWindow, object: nil)
    center.addObserver(self, selector: #selector(reloadConfig), name: .misttyReloadConfig, object: nil)
    center.addObserver(self, selector: #selector(applyStyle), name: .misttyConfigDidReload, object: nil)
  }

  func configure(_ client: DaemonClient, attachment: UUID) {
    self.client = client
    replica.onShow = { [weak self, weak client] identity in
      guard let self, let client, let pane = self.resolve(identity) else { return nil }
      return PaneDisplay(pane: pane, store: self.store).subscribe(client: client, attachment: attachment)
    }
    replica.onFocus = { [weak client] pane, sequence in client?.reportFocus(pane, through: sequence) }
    client.viewport = { [weak self] cursor in
      guard let pane = self?.resolve(cursor.pane), pane.remoteCursor == cursor,
            let view = pane.surfaceViewIfLoaded, view.window?.isVisible == true else { return nil }
      return view.scrolledViewport
    }
    client.onReload = { revision in
      if revision != nil {
        MisttyApp.reloadConfig()
      } else if DaemonMode.fixtureRoot == nil {
        let alert = NSAlert()
        alert.messageText = "Mistty daemon could not reload config.toml"
        alert.informativeText = "Check the file for errors. Your previous settings are still in use."
        alert.runModal()
      }
    }
    guard DaemonMode.fixtureRoot == nil else { return }
    replica.onBanner = { NotificationService.shared.presentDaemonBanner($0) }
    client.clipboard = DaemonClient.Clipboard(attachment: attachment, window: { [weak self] identity in
      guard let pane = self?.resolve(identity), pane.remoteCursor != nil,
            let window = pane.surfaceViewIfLoaded?.window, window.isVisible,
            !window.isMiniaturized else { return nil }
      return window
    }, reply: { [weak client] in client?.reply($0) })
  }

  func resolve(_ identity: PaneIdentity) -> MisttyPane? {
    let pane = store.pane(byId: identity.id)?.pane ?? store.popup(byPaneId: identity.id)?.popup.pane
    return pane?.identity == identity ? pane : nil
  }

  @objc private func updateVisibility() {
    guard !quitting else { return }
    let visible = replica.state.windows.filter {
      guard let window = windows[$0.id] else { return false }
      return window.isVisible && !window.isMiniaturized && !NSApp.isHidden
    }
    replica.setVisible(visible.flatMap(\.visiblePanes))
    store.scheduleAttentionReview()
  }

  func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
  func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

  func reconcile(_ state: WorkspaceState) {
    guard !quitting else { return }
    reconciling = true
    defer { reconciling = false }
    store.project(state)
    for tracked in store.trackedNSWindows {
      if let window = tracked.window, let previous = window.firstResponder as? TerminalSurfaceView,
         previous.pane !== tracked.state?.terminalInputPane {
        window.makeFirstResponder(nil)
      }
    }
    let ids = Set(state.windows.map(\.id))
    for (id, window) in windows where !ids.contains(id) {
      window.close()
    }
    let selected = replica.pendingWindowFocus.flatMap { ids.contains($0) ? $0 : nil } ?? state.activeWindowID
    let missingActive = selected.flatMap { windows[$0] } == nil
    for model in store.windows where windows[model.id] == nil {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.isRestorable = false
      window.title = "Mistty"
      window.delegate = self
      windows[model.id] = window
      store.registerNSWindow(window, for: model)
      MisttyApp.applyTitleBarStyle(config.config.ui.titleBarStyle, to: window)
      window.contentView = NSHostingView(rootView: DaemonWindowRoot(
        state: model, router: commandRouter, replica: replica, config: config))
      window.center()
      cascade = window.cascadeTopLeft(from: cascade)
      if model.id != selected { present(window, false) }
    }
    if selectedWindowID != selected || missingActive,
       let id = selected, let window = windows[id] {
      selectedWindowID = id
      present(window, true)
    }
    updateVisibility()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard !reconciling, !quitting, replica.isReady,
          let id = windows.first(where: { $0.value === sender })?.key,
          pendingClose.insert(id).inserted else { return false }
    replica.enqueue(.closeWindow(id)) { [weak self] _ in self?.pendingClose.remove(id) }
    return false
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
          let id = windows.first(where: { $0.value === window })?.key else { return }
    store.unregisterNSWindow(window)
    windows[id] = nil
    commandRouter.unregister(windowID: id)
    window.delegate = nil
    if !reconciling { updateVisibility() }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    guard !reconciling, !quitting,
          let window = notification.object as? NSWindow,
          let id = windows.first(where: { $0.value === window })?.key else { return }
    selectedWindowID = id
    guard replica.isReady, (replica.pendingWindowFocus ?? replica.state.activeWindowID) != id else { return }
    replica.enqueue(.focusWindow(id)) { [weak self] result in
      guard case .failure = result, let self, self.replica.isReady else { return }
      self.reconcile(self.replica.state)
    }
  }

  func newWindow() {
    replica.enqueue(.createWindow(sidebarVisible: config.config.sidebarVisible))
  }

  func reopenApplication() {
    guard replica.isReady else { return }
    if store.windows.isEmpty {
      newWindow()
    } else {
      reconcile(replica.state)
      if let id = selectedWindowID, let window = windows[id] {
        if window.isMiniaturized { window.deminiaturize(nil) }
        present(window, true)
      }
    }
  }

  @objc private func reopen() {
    guard replica.state.canReopenWindow else { NSSound.beep(); return }
    replica.enqueue(.reopenWindow)
  }

  @objc private func toggleSidebar() {
    guard let window = store.focusedWindow() else { return }
    replica.enqueue(.setSidebar(window: window.id, visible: !window.sidebarVisible))
  }

  @objc private func closeWindow() {
    if store.isTerminalWindowKey() { NSApp.keyWindow?.performClose(nil) }
  }

  @objc private func reloadConfig() {
    client?.reloadConfig()
  }

  @objc private func applyStyle() {
    config.refresh()
    for window in windows.values {
      MisttyApp.applyTitleBarStyle(config.config.ui.titleBarStyle, to: window)
    }
  }

  func quit() {
    quitting = true
    replica.disconnect()
    for window in windows.values { window.close() }
  }
}

private struct DaemonWindowRoot: View {
  let state: WindowState
  let router: WindowCommandRouter
  let replica: WorkspaceReplica
  let config: ConfigStore
  #if DEBUG
    private let fixedGrid = DaemonMode.fixtureRoot != nil
      && ProcessInfo.processInfo.environment["MISTTY_FIXTURE_FIXED_GRID"] == "1"
  #endif

  var body: some View {
    ContentView(state: state, windowsStore: state.store, commandRouter: router, configStore: config)
      .applyTopSafeArea(style: config.config.ui.titleBarStyle)
      #if DEBUG
        .padding([.bottom, .trailing], state.fixtureInset)
        .frame(width: fixedGrid ? 780 : nil, height: fixedGrid ? 540 : nil)
      #endif
      .disabled(!replica.isReady)
      .overlay {
        if let message = replica.statusMessage {
          Text(message).allowsHitTesting(false)
            .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
      }
  }
}
