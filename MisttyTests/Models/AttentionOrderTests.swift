import XCTest
@testable import Mistty
import MisttyShared

@MainActor
final class AttentionOrderTests: XCTestCase {
  func testReviewUsesPendingItemsAcrossWindows() {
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
    XCTAssertEqual(store.attentionReview, .picker)
    store.record(.agent("claude", .working), paneID: a.id, viewed: false)
    XCTAssertEqual(store.attentionReview, .focus(c.id))
    store.record(.agent("claude", .working), paneID: c.id, viewed: false)
    XCTAssertEqual(store.attentionReview, .none)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(running: 2, idle: 1))
  }

  func testGlobalCountsIncludeReviewedAgentsAndExcludeLegacyBell() {
    let store = WindowsStore()
    let directory = URL(fileURLWithPath: "/tmp")
    let first = store.createWindow().createSession(name: "First", directory: directory).activeTab!
    let done = first.activePane!
    first.splitActivePane(direction: .horizontal)
    let running = first.activePane!
    let second = store.createWindow().createSession(name: "Second", directory: directory).activeTab!
    let waiting = second.activePane!

    first.hasBell = true
    XCTAssertTrue(first.hasUnread)
    XCTAssertEqual(first.unreadReason, .notification)
    XCTAssertTrue(store.attentionRows.isEmpty)
    XCTAssertEqual(store.attentionCounts, AttentionCounts())

    store.record(.agent("codex", .done), paneID: done.id, viewed: false)
    store.record(.agent("claude", .working), paneID: running.id, viewed: false)
    store.record(.agent("codex", .needsInput), paneID: waiting.id, viewed: false)
    store.record(.review, paneID: done.id, viewed: true)

    XCTAssertEqual(store.attentionCounts, AttentionCounts(waiting: 1, running: 1, idle: 1, pending: 1))
    XCTAssertEqual(store.attentionRows.map(\.id), [waiting.id])
    XCTAssertTrue(first.hasUnread)
    first.hasBell = false
    XCTAssertFalse(first.hasUnread)
  }

  func testToolbarDistinguishesNotificationsFromAgentActivity() throws {
    let store = WindowsStore()
    let session = store.createWindow().createSession(name: "Test", directory: URL(fileURLWithPath: "/tmp"))
    let pane = try XCTUnwrap(session.activeTab?.activePane)
    store.record(.osc("Build", "Ready"), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(notifications: 1, pending: 1))
    XCTAssertEqual(store.attentionCounts.tracked, 0)

    store.record(.agent("claude", .needsInput), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(waiting: 1, pending: 1))
    store.record(.agent("claude", .working), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(running: 1, notifications: 1, pending: 1))
    store.record(.agent("claude", .done), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(completed: 1, pending: 1))
    store.record(.review, paneID: pane.id, viewed: true)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(idle: 1))
    store.record(.agent("claude", .idle), paneID: pane.id, viewed: true)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(idle: 1))
    XCTAssertEqual(store.attentionCounts.tracked, 1)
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
    XCTAssertEqual(store.attentionReview, .focus(a.id))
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
    XCTAssertEqual(tab.unreadReason, .completed)
    XCTAssertTrue(tab.hasUnread)
    store.record(.review, paneID: pane.id, viewed: true)
    XCTAssertNil(tab.unreadReason)
    XCTAssertFalse(tab.hasUnread)
    store.record(.osc("Build", "Ready"), paneID: pane.id, viewed: false)
    XCTAssertEqual(store.attentionRows.first?.reason, .notification)
    XCTAssertEqual(tab.unreadReason, .notification)
    XCTAssertEqual(store.attentionRows.first?.status, .idle)
    XCTAssertEqual(tab.sidebarAgentStatus, .idle)
    XCTAssertTrue(tab.hasUnread)
  }

  func testCompletionCheckmarkClearsAfterReviewingEachSplit() throws {
    let store = WindowsStore()
    let tab = store.createWindow().createSession(name: "Test", directory: URL(fileURLWithPath: "/tmp")).tabs[0]
    let first = try XCTUnwrap(tab.activePane)
    tab.splitActivePane(direction: .horizontal)
    let second = try XCTUnwrap(tab.activePane)
    store.record(.agent("codex", .done), paneID: first.id, viewed: false)
    store.record(.agent("claude", .done), paneID: second.id, viewed: false)
    XCTAssertEqual(tab.sidebarAgentStatus, .done)

    store.record(.review, paneID: first.id, viewed: true)
    XCTAssertEqual(tab.sidebarAgentStatus, .done)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(completed: 1, idle: 1, pending: 1))
    store.record(.review, paneID: second.id, viewed: true)
    XCTAssertEqual(tab.sidebarAgentStatus, .idle)
    XCTAssertEqual(store.attentionCounts, AttentionCounts(idle: 2))

    store.record(.agent("codex", .working), paneID: first.id, viewed: true)
    XCTAssertEqual(tab.sidebarAgentStatus, .working)
    store.record(.agent("codex", .done), paneID: first.id, viewed: true)
    XCTAssertEqual(tab.sidebarAgentStatus, .idle)
    store.record(.agent("codex", .working), paneID: first.id, viewed: false)
    store.record(.agent("codex", .done), paneID: first.id, viewed: false)
    XCTAssertEqual(tab.sidebarAgentStatus, .done)
  }

  func testWaitingSplitTakesPriorityOverUnreadCompletion() {
    let store = WindowsStore()
    let tab = store.createWindow().createSession(name: "Test", directory: URL(fileURLWithPath: "/tmp")).activeTab!
    let done = tab.activePane!
    tab.splitActivePane(direction: .horizontal)
    let waiting = tab.activePane!
    store.record(.agent("codex", .done), paneID: done.id, viewed: false)
    store.record(.agent("claude", .needsInput), paneID: waiting.id, viewed: false)
    XCTAssertEqual(tab.unreadReason, .waiting)
    store.record(.agent("claude", .working), paneID: waiting.id, viewed: false)
    XCTAssertEqual(tab.unreadReason, .completed)
  }
}
