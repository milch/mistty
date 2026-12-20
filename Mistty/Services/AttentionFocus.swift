import AppKit

enum AttentionFocus {
  static let terminalFocusChanged = Notification.Name("MisttyTerminalFocusChanged")
  static let willJumpToPane = Notification.Name("MisttyWillJumpToAttentionPane")

  @MainActor
  static func prepareWindowForJump(_ window: NSWindow) {
    NotificationCenter.default.post(name: willJumpToPane, object: window)
    if hasTextResponder(in: window) {
      window.makeFirstResponder(nil)
    }
  }

  @MainActor
  static func hasTextResponder(in window: NSWindow) -> Bool {
    if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
      return (editor.delegate as? NSView)?.window === window
    }
    if let textView = window.firstResponder as? NSText {
      return textView.window === window
    }
    return window.firstResponder is NSTextField
  }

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

  private var reviewedTerminal: MisttyPane? {
    guard attentionFocusAttempt == nil, let app = NSApp, app.isActive,
          let window = app.keyWindow, window.isKeyWindow, window.isVisible, !window.isMiniaturized,
          let session = focusedWindow()?.activeSession,
          let pane = session.activePopup?.pane ?? session.activeTab?.activePane,
          session.activePopup != nil || viewedPaneID == pane.id,
          attentionPickerRestoringPaneID != pane.id,
          let surface = pane.surfaceViewIfLoaded, surface.window === window,
          window.firstResponder === surface, !surface.isHiddenOrHasHiddenAncestor else { return nil }
    return pane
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
    if let replica {
      replica.review(reviewedTerminal)
      return
    }
    guard attentionFocusAttempt == nil else { return }
    let paneID = viewedPaneID
    if let paneID, attentionPickerRestoringPaneID == paneID { return }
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
    AttentionFocus.prepareWindowForJump(window)
    resolved.window.activeSession?.hideActivePopup()
    if resolved.window.activeSession !== resolved.session {
      resolved.session.hideActivePopup()
    }
    if let replica {
      replica.enqueue(.focusPane(resolved.pane.identity)) { [weak self, weak window, weak pane = resolved.pane] result in
        guard let self, self.attentionFocusAttempt?.token == token else { return }
        guard case .success = result else {
          self.attentionFocusAttempt = nil
          return
        }
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        self.finishAttentionFocus(token: token, pane: pane, window: window)
      }
      return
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
      self?.finishAttentionFocus(token: token, pane: pane, window: window)
    }
  }

  func finishAttentionFocus(
    token: UUID, pane: MisttyPane?, window: NSWindow?, retriesRemaining: Int = 6
  ) {
    guard let attempt = attentionFocusAttempt, attempt.token == token else { return }
    guard let window, let pane, let current = self.pane(byId: attempt.paneID),
      current.pane === pane,
      trackedNSWindow(byId: current.window.id)?.window === window,
      current.window.activeSession === current.session,
      current.session.activeTab === current.tab,
      current.tab.activePane === pane,
      current.session.activePopup?.isVisible != true
    else {
      attentionFocusAttempt = nil
      return
    }

    window.contentView?.layoutSubtreeIfNeeded()
    guard let surface = pane.surfaceViewIfLoaded, surface.window === window,
      !AttentionFocus.hasTextResponder(in: window)
    else {
      guard retriesRemaining > 0 else {
        attentionFocusAttempt = nil
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) {
        [weak self, weak pane, weak window] in
        self?.finishAttentionFocus(
          token: token, pane: pane, window: window, retriesRemaining: retriesRemaining - 1)
      }
      return
    }

    window.makeFirstResponder(surface)
    let didFocus = viewedPaneID == pane.id
    attentionFocusAttempt = nil
    if didFocus { reviewFocusedPane() }
  }
}
