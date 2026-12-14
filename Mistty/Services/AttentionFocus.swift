import AppKit

enum AttentionFocus {
  static let terminalFocusChanged = Notification.Name("MisttyTerminalFocusChanged")

  static func reviewable(selected: Int?, responder: Int?, target: Int?) -> Int? {
    guard let selected, selected == responder, target == nil || target == selected else {
      return nil
    }
    return selected
  }
}

extension WindowsStore {
  var viewedPaneID: Int? {
    guard let app = NSApp, app.isActive,
      let window = app.keyWindow, window.isKeyWindow,
      let state = focusedWindow(),
      let session = state.activeSession,
      let tab = session.activeTab,
      let pane = tab.activePane,
      session.activePopup?.isVisible != true,
      tab.zoomedPane == nil || tab.zoomedPane === pane,
      let surface = pane.surfaceViewIfLoaded,
      surface.window === window
    else { return nil }

    let responder = window.firstResponder === surface ? pane.id : nil
    return AttentionFocus.reviewable(
      selected: pane.id, responder: responder, target: attentionFocusAttempt?.paneID)
  }

  func scheduleAttentionReview() {
    guard !attentionReviewScheduled else { return }
    attentionReviewScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.attentionReviewScheduled = false
      self.reviewFocusedPane()
    }
  }

  func reviewFocusedPane() {
    guard attentionFocusAttempt == nil else { return }
    let paneID = viewedPaneID
    if let paneID, attentionPickerRestoringPaneID == paneID { return }
    updateAttentionFocus(paneID)
    guard let paneID, let resolved = pane(byId: paneID), resolved.pane.attention.unread else {
      return
    }
    record(.review, paneID: paneID, viewed: true)
  }

  func restoreFocusAfterSessionPicker(in state: WindowState, confirmedSelection: Bool) {
    guard attentionFocusAttempt == nil, let pane = state.activeSession?.activeTab?.activePane
    else { return }
    attentionPickerRestoringPaneID = confirmedSelection ? nil : pane.id
    pane.focusKeyboardInput()
    if confirmedSelection {
      scheduleAttentionReview()
      return
    }
    DispatchQueue.main.async { [weak self] in
      DispatchQueue.main.async { [weak self] in
        if self?.attentionPickerRestoringPaneID == pane.id {
          self?.attentionPickerRestoringPaneID = nil
        }
      }
    }
  }

  func focusAttention(paneID: Int) {
    guard let resolved = pane(byId: paneID),
      let window = trackedNSWindow(byId: resolved.window.id)?.window
    else { return }

    let token = UUID()
    attentionFocusAttempt = (paneID, token)
    resolved.window.activeSession?.hideActivePopup()
    if resolved.window.activeSession !== resolved.session {
      resolved.session.hideActivePopup()
    }
    if let zoomed = resolved.tab.zoomedPane, zoomed !== resolved.pane {
      resolved.tab.zoomedPane = nil
    }
    resolved.window.activeSession = resolved.session
    resolved.session.activeTab = resolved.tab
    resolved.tab.activePane = resolved.pane
    if window.isMiniaturized { window.deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)

    DispatchQueue.main.async { [weak self, weak window, weak pane = resolved.pane] in
      guard let self, self.attentionFocusAttempt?.token == token else { return }
      guard let window, let pane, let current = self.pane(byId: paneID),
        current.pane === pane,
        self.trackedNSWindow(byId: current.window.id)?.window === window,
        current.window.activeSession === current.session,
        current.session.activeTab === current.tab,
        current.tab.activePane === pane
      else {
        self.attentionFocusAttempt = nil
        return
      }

      window.contentView?.layoutSubtreeIfNeeded()
      current.tab.focusPane(pane)
      DispatchQueue.main.async { [weak self, weak pane] in
        guard let self, self.attentionFocusAttempt?.token == token else { return }
        let didFocus = self.viewedPaneID == paneID && self.pane(byId: paneID)?.pane === pane
        self.attentionFocusAttempt = nil
        if didFocus { self.reviewFocusedPane() }
      }
    }
  }
}
