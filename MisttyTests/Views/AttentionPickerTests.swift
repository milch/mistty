import XCTest

@testable import Mistty

@MainActor
final class AttentionPickerTests: XCTestCase {
  func testAttentionOnlyPickerExcludesOrdinaryResultsAndNewSessions() async {
    let store = WindowsStore()
    let window = store.createWindow()
    _ = window.createSession(name: "Ordinary", directory: URL(fileURLWithPath: "/tmp"))
    let vm = SessionManagerViewModel(
      state: window, windowsStore: store, attentionOnly: true,
      recentDirectories: { XCTFail("Unexpected directory lookup"); return [] },
      sshHosts: { XCTFail("Unexpected SSH lookup"); return [] })
    await vm.load()
    let done = row(id: 2, title: "Build", reason: .completed)
    let notice = row(id: 3, title: "Deployment", reason: .notification)
    vm.refreshAttention([row(id: 1, title: "Fix", reason: .waiting), done, notice])
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-1", "attention-2", "attention-3"])
    XCTAssertEqual(vm.selectedIndex, 0)
    vm.moveDown()
    vm.refreshAttention([done, notice])
    XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "attention-2")
    vm.updateQuery("Deployment")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-3"])
    vm.updateQuery("Ordinary")
    XCTAssertTrue(vm.filteredItems.isEmpty)
    vm.confirmSelection()
    XCTAssertFalse(vm.didConfirmSelection)
  }

  func testLiveSelectionAndFilter() async {
    let store = WindowsStore()
    let window = store.createWindow()
    let vm = SessionManagerViewModel(
      state: window, windowsStore: store, recentDirectories: { [] }, sshHosts: { [] })
    let fixWaiting = row(id: 2, title: "Fix restoration", reason: .waiting)
    let completed = row(id: 3, title: "Fix picker", reason: .completed)
    let earlierWaiting = row(id: 1, title: "Fix setup", reason: .waiting)

    await vm.load()
    vm.refreshAttention([fixWaiting, completed])
    vm.updateQuery("is:waiting fix")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-2"])
    vm.refreshAttention([earlierWaiting, fixWaiting])
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-1", "attention-2"])
    XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "attention-2")
    vm.refreshAttention([earlierWaiting])
    XCTAssertEqual(vm.selectedIndex, 0)
    vm.updateQuery("is:waiting missing")
    XCTAssertTrue(vm.filteredItems.isEmpty)
    vm.moveDown()
    vm.confirmSelection()
    XCTAssertFalse(vm.didConfirmSelection)
  }

  func testLoadingDirectoriesPreservesKeyboardSelection() async {
    let store = WindowsStore()
    let window = store.createWindow()
    let (started, signalStarted) = AsyncStream<Void>.makeStream()
    var finishLoad: CheckedContinuation<[URL], Never>?
    let vm = SessionManagerViewModel(
      state: window, windowsStore: store,
      recentDirectories: {
        await withCheckedContinuation { continuation in
          finishLoad = continuation
          signalStarted.yield(())
          signalStarted.finish()
        }
      },
      sshHosts: { [] })
    let load = Task { await vm.load() }
    var startedIterator = started.makeAsyncIterator()
    _ = await startedIterator.next()

    vm.refreshAttention([
      row(id: 1, title: "Fix setup", reason: .waiting),
      row(id: 2, title: "Fix restoration", reason: .waiting),
    ])
    vm.updateQuery("is:waiting")
    vm.moveDown()
    XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "attention-2")

    finishLoad?.resume(returning: [URL(fileURLWithPath: "/tmp/project")])
    await load.value
    XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "attention-2")
  }

  func testSearchFieldsAndDefaultSelection() async {
    let store = WindowsStore()
    let window = store.createWindow()
    let directory = URL(fileURLWithPath: "/tmp")
    let session = window.createSession(name: "Existing session", directory: directory)
    window.createSession(name: "Current session", directory: directory)
    let vm = SessionManagerViewModel(
      state: window, windowsStore: store, recentDirectories: { [] }, sshHosts: { [] })
    vm.refreshAttention([
      row(id: 1, title: "Fix setup", reason: .notification, summary: "Cleanup needed"),
      row(id: 2, title: "Fix", reason: .waiting, summary: "Cleanup needed"),
    ])
    await vm.load()

    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-1", "attention-2", "session-\(session.id)"])
    XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "session-\(session.id)")
    vm.updateQuery("fix project codex cleanup")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-1", "attention-2", "new-session"])
    vm.updateQuery("is:waiting")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-2"])
    vm.updateQuery("fix is:waiting")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["new-session"])
    vm.updateQuery("is:waitingx")
    XCTAssertEqual(vm.filteredItems.map(\.id), ["new-session"])
  }

  func testStaleClickCannotConfirmReplacementAtSameIndex() async {
    let store = WindowsStore()
    let window = store.createWindow()
    let vm = SessionManagerViewModel(
      state: window, windowsStore: store, recentDirectories: { [] }, sshHosts: { [] })
    await vm.load()
    vm.updateQuery("fix")
    vm.refreshAttention([row(id: 1, title: "Fix setup", reason: .waiting)])
    let clickedID = vm.filteredItems[0].id
    vm.refreshAttention([])
    XCTAssertEqual(vm.filteredItems.map(\.id), ["new-session"])

    vm.confirmSelection(itemID: clickedID) {
      XCTFail("A stale click dismissed the picker")
    }
    XCTAssertFalse(vm.didConfirmSelection)
    XCTAssertTrue(window.sessions.isEmpty)
  }

  private func row(
    id: Int, title: String, reason: AttentionRow.Reason, summary: String? = nil
  ) -> AttentionRow {
    AttentionRow(
      id: id, windowID: 1, title: title, session: "Project", agent: "Codex",
      status: reason == .waiting ? .needsInput : .done, summary: summary, reason: reason,
      unread: true, order: UInt64(id))
  }
}
