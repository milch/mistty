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
  func testPendingKeyboardFocusAppliesWhenSurfaceBecomesActiveAfterMount() {
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = false }
    let pane = MisttyPane(id: 1)
    let surface = pane.surfaceView
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 160, height: 120),
      styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    surface.requestKeyboardFocus()
    window.contentView?.addSubview(surface)
    XCTAssertFalse(window.firstResponder === surface)

    surface.isActive = true
    XCTAssertTrue(window.firstResponder === surface)
  }
}
