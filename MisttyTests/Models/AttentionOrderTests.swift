import XCTest
@testable import Mistty
import MisttyShared

@MainActor
final class AttentionOrderTests: XCTestCase {
  func testMiddleReviewKeepsPlace() {
    let store = WindowsStore()
    let directory = URL(fileURLWithPath: "/tmp")
    let first = store.createWindow().createSession(name: "First", directory: directory).activeTab!
    let a = first.activePane!
    first.splitActivePane(direction: .horizontal)
    let b = first.activePane!
    let c = store.createWindow().createSession(name: "Second", directory: directory).activeTab!.activePane!

    for (pane, status) in [(a, AgentStatus.needsInput), (b, .done), (c, .needsInput)] {
      store.record(.agent("claude", status), paneID: pane.id, viewed: false)
    }
    store.record(.review, paneID: b.id, viewed: true)
    store.record(.review, paneID: b.id, viewed: true)
    XCTAssertEqual(store.attentionRows.map(\.id), [a.id, c.id])
    XCTAssertEqual(store.nextAttentionID(focused: b.id), c.id)
    XCTAssertEqual(store.nextAttentionID(focused: c.id), a.id)
    XCTAssertEqual(store.nextAttentionID(focused: b.id), a.id)
    XCTAssertEqual(store.attentionCounts.completed, 1)
  }

  func testMoveCloseRestore() {
    let store = WindowsStore()
    let directory = URL(fileURLWithPath: "/tmp")
    let source = store.createWindow().createSession(name: "Source", directory: directory).activeTab!
    let destination = store.createWindow()
    let destinationTab = destination.createSession(name: "Destination", directory: directory).activeTab!
    let a = source.activePane!
    source.splitActivePane(direction: .horizontal)

    store.record(.agent("claude", .needsInput), paneID: a.id, viewed: false)
    XCTAssertNil(store.nextAttentionID(focused: a.id))
    source.detachPane(a)
    destinationTab.addExistingPane(a, direction: .horizontal)
    XCTAssertEqual(store.attentionRows.first?.windowID, destination.id)

    let snapshot = store.takeSnapshot()
    store.closeWindow(destination)
    XCTAssertTrue(store.attentionRows.isEmpty)

    let restored = WindowsStore()
    restored.restore(from: snapshot, config: MisttyConfig.current.restore)
    for state in restored.pendingRestoreStates {
      restored.registerRestoredWindow(state)
    }
    XCTAssertNotNil(restored.pane(byId: a.id))
    XCTAssertTrue(restored.attentionRows.isEmpty)
  }

  func testReviewedCompletionWithNewNotificationUsesNotificationReason() {
    let store = WindowsStore()
    let directory = URL(fileURLWithPath: "/tmp")
    let tab = store.createWindow().createSession(name: "First", directory: directory).activeTab!
    let pane = tab.activePane!

    store.record(.agent("claude", .done), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionRows.first?.reason, .completed)
    XCTAssertTrue(tab.hasUnread)
    store.record(.review, paneID: pane.id, viewed: true)
    XCTAssertFalse(tab.hasUnread)
    store.record(.osc("Build", "Ready"), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionRows.first?.reason, .notification)
    XCTAssertEqual(store.attentionRows.first?.status, .done)
    XCTAssertTrue(tab.hasUnread)
  }
}
