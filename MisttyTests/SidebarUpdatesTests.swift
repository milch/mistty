import AppKit
import SwiftUI
import XCTest

@testable import Mistty

final class SidebarUpdatesTests: XCTestCase {
  @MainActor
  func testAddingTabsWithOverlappingSessionTabAndPaneIDs() async throws {
    let store = WindowsStore()
    let state = store.createWindow()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 260, height: 600),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(
      rootView: SidebarView(state: state, windowsStore: store, width: .constant(260)))
    window.contentView = host
    window.layoutIfNeeded()
    let outline = try XCTUnwrap(findOutline(in: host))

    func checkRows(_ expected: Int, line: UInt = #line) async throws {
      let deadline = ContinuousClock.now + .seconds(1)
      repeat {
        host.layoutSubtreeIfNeeded()
        if outline.numberOfRows == expected { return }
        try await Task.sleep(for: .milliseconds(10))
      } while ContinuousClock.now < deadline
      XCTAssertEqual(outline.numberOfRows, expected, line: line)
    }

    let session = state.createSession(name: "Test", directory: URL(fileURLWithPath: "/tmp"))
    let tab = try XCTUnwrap(session.activeTab)
    let pane = try XCTUnwrap(tab.activePane)
    XCTAssertEqual(session.id, tab.id)
    XCTAssertEqual(tab.id, pane.id)
    try await checkRows(3)
    session.addTab()
    try await checkRows(4)
    session.addTab()
    try await checkRows(5)

    store.record(.osc("Build", "Done"), paneID: pane.id, viewed: false)
    try await checkRows(7)
    session.addTab()
    try await checkRows(8)
    store.record(.review, paneID: pane.id, viewed: true)
    try await checkRows(6)
    session.closeTab(tab)
    try await checkRows(5)
  }

  @MainActor
  private func findOutline(in view: NSView) -> NSOutlineView? {
    if let outline = view as? NSOutlineView { return outline }
    for child in view.subviews {
      if let outline = findOutline(in: child) { return outline }
    }
    return nil
  }
}
