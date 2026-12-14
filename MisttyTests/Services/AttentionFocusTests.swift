import AppKit
import XCTest

@testable import Mistty

final class AttentionFocusTests: XCTestCase {
  func testJumpDoesNotReviewTransientSelection() {
    XCTAssertNil(AttentionFocus.reviewable(selected: 1, responder: 1, target: 2))
    XCTAssertNil(AttentionFocus.reviewable(selected: 2, responder: 1, target: 2))
    XCTAssertEqual(AttentionFocus.reviewable(selected: 2, responder: 2, target: 2), 2)
    XCTAssertNil(AttentionFocus.reviewable(selected: 2, responder: nil, target: nil))
  }

  @MainActor
  func testReviewCanTargetSelectedPaneWhileTextFieldHasFocus() {
    let (store, window, pane) = makeFocusFixture()
    defer { window.close() }
    let state = store.windows[0]
    let field = NSTextField(frame: window.contentView?.bounds ?? .zero)
    window.contentView?.addSubview(field)
    window.makeFirstResponder(field)
    XCTAssertTrue(AttentionFocus.hasTextResponder(in: window))
    store.record(.osc("Build", "Done"), paneID: pane.id, viewed: false)

    let content = ContentView(
      state: state, windowsStore: store, commandRouter: WindowCommandRouter(windowsStore: store),
      configStore: ConfigStore(config: .default))
    XCTAssertEqual(content.nextReviewPaneID, pane.id)
  }

  @MainActor
  func testPickerSelectionAllowsReviewAndDismissalSuppressesIt() async {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let store = WindowsStore()
    let window = store.createWindow()
    let directory = URL(fileURLWithPath: "/tmp")
    let previous = window.createSession(name: "previous", directory: directory)
    let selected = window.createSession(name: "selected", directory: directory)
    window.activeSession = previous
    let frecencyURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("attention-focus-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: frecencyURL) }
    let picker = SessionManagerViewModel(
      state: window,
      windowsStore: store,
      frecencyService: FrecencyService(storageURL: frecencyURL),
      recentDirectories: { [] },
      sshHosts: { [] })
    await picker.load()

    store.restoreFocusAfterSessionPicker(in: window, confirmedSelection: picker.didConfirmSelection)
    XCTAssertEqual(store.attentionPickerRestoringPaneID, previous.activeTab?.activePane?.id)

    picker.confirmSelection()
    XCTAssertTrue(window.activeSession === selected)
    store.restoreFocusAfterSessionPicker(in: window, confirmedSelection: picker.didConfirmSelection)
    XCTAssertNil(store.attentionPickerRestoringPaneID)
  }

  @MainActor
  func testLiveAttentionAttemptFocusesLateSurface() {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let (store, window, pane) = makeFocusFixture()
    defer { window.close() }
    let token = UUID()
    store.attentionFocusAttempt = (pane.id, token)
    let surface = pane.surfaceView

    store.finishAttentionFocus(token: token, pane: pane, window: window)
    XCTAssertEqual(store.attentionFocusAttempt?.token, token)
    XCTAssertFalse(window.firstResponder === surface)

    window.contentView?.addSubview(surface)
    store.finishAttentionFocus(token: token, pane: pane, window: window)
    XCTAssertTrue(window.firstResponder === surface)
    XCTAssertNil(store.attentionFocusAttempt)
  }

  @MainActor
  func testExpiredAttentionAttemptDoesNotStealTextFocusOnLateMount() {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let (store, window, pane) = makeFocusFixture()
    defer { window.close() }
    let token = UUID()
    store.attentionFocusAttempt = (pane.id, token)
    store.finishAttentionFocus(token: token, pane: pane, window: window, retriesRemaining: 0)
    XCTAssertNil(store.attentionFocusAttempt)

    let picker = NSTextView(frame: window.contentView?.bounds ?? .zero)
    window.contentView?.addSubview(picker)
    window.makeFirstResponder(picker)
    XCTAssertTrue(window.firstResponder === picker)

    let surface = pane.surfaceView
    surface.isActive = true
    window.contentView?.addSubview(surface)
    store.finishAttentionFocus(token: token, pane: pane, window: window)
    XCTAssertTrue(window.firstResponder === picker)
  }

  @MainActor
  func testIntentionalJumpEndsOrdinaryEditing() {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let (store, window, pane) = makeFocusFixture()
    defer { window.close() }
    let field = NSTextField(frame: window.contentView?.bounds ?? .zero)
    window.contentView?.addSubview(field)
    window.makeFirstResponder(field)
    XCTAssertTrue(AttentionFocus.hasTextResponder(in: window))

    let token = UUID()
    store.attentionFocusAttempt = (pane.id, token)
    AttentionFocus.prepareWindowForJump(window)
    XCTAssertFalse(AttentionFocus.hasTextResponder(in: window))

    let surface = pane.surfaceView
    window.contentView?.addSubview(surface)
    store.finishAttentionFocus(token: token, pane: pane, window: window)
    XCTAssertTrue(window.firstResponder === surface)
  }

  @MainActor
  func testPendingJumpDoesNotEndEditingThatStartsAfterward() {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let (store, window, pane) = makeFocusFixture()
    defer { window.close() }
    let token = UUID()
    store.attentionFocusAttempt = (pane.id, token)
    AttentionFocus.prepareWindowForJump(window)

    let field = NSTextField(frame: window.contentView?.bounds ?? .zero)
    window.contentView?.addSubview(field)
    window.makeFirstResponder(field)
    XCTAssertTrue(AttentionFocus.hasTextResponder(in: window))
    let responder = window.firstResponder

    let surface = pane.surfaceView
    window.contentView?.addSubview(surface)
    store.finishAttentionFocus(token: token, pane: pane, window: window, retriesRemaining: 0)
    XCTAssertTrue(window.firstResponder === responder)
    XCTAssertNil(store.attentionFocusAttempt)
  }

  @MainActor
  private func makeFocusFixture() -> (WindowsStore, NSWindow, MisttyPane) {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 160, height: 120),
      styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let store = WindowsStore()
    let state = store.createWindow()
    store.registerNSWindow(window, for: state)
    let session = state.createSession(name: "terminal", directory: URL(fileURLWithPath: "/tmp"))
    return (store, window, session.activeTab!.activePane!)
  }
}
