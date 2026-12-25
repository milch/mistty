import XCTest

@testable import Mistty
@testable import MisttyShared

@MainActor
final class AgentRestorationTests: XCTestCase {
  private let firstID = "019bb93c-9a9b-749b-977c-e5d27bb495dc"
  private let secondID = "d7f7486e-2abd-450b-bfbb-082de57d0edc"
  private let directory = URL(fileURLWithPath: "/tmp")

  func testSessionChangesInvalidateSnapshotWithoutLayoutChanges() async throws {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(name: "work", directory: directory).tabs[0].panes[0]
    _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))
    for starting in [true, false] {
      let changed = expectation(description: "session changed")
      _ = withObservationTracking {
        store.takeSnapshot()
      } onChange: {
        changed.fulfill()
      }
      if starting {
        XCTAssertTrue(pane.bindAgentSession(firstID, starting: true))
      } else {
        pane.endAgentSession(store: store)
      }
      await fulfillment(of: [changed], timeout: 0.2)
    }
  }

  func testExactSessionTakesPriorityAndInvalidMetadataFallsBackToRules() throws {
    func restoredCommand(agent: String, id: String) throws -> String? {
      let data = try JSONSerialization.data(withJSONObject: [
        "id": 9, "agentSession": ["agent": agent, "sessionID": id],
        "captured": ["executable": "claude", "argv": ["claude", "original prompt"]],
      ])
      let pane = try JSONDecoder().decode(PaneSnapshot.self, from: data)
      let config = RestoreConfig(commands: [.init(match: "claude", strategy: "claude --resume")])
      var panes: [Int: MisttyPane] = [:]
      var maxID = 0
      _ = WindowsStore.restoreLayoutNode(.leaf(pane: pane), config: config, panes: &panes, maxPaneID: &maxID)
      return panes[9]?.command
    }

    XCTAssertEqual(
      try restoredCommand(agent: "claude", id: firstID),
      #""$MISTTY_BIN_DIR/claude" --resume \#(firstID)"#)
    XCTAssertEqual(try restoredCommand(agent: "other", id: firstID), "claude --resume")
    for id in ["", "--last", "\(firstID)\nexit", "\(firstID)\0;exit"] {
      XCTAssertEqual(try restoredCommand(agent: "codex", id: id), "claude --resume")
    }
  }

  func testReplacementExitAndManualStatusCannotReviveAPreviousConversation() throws {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(name: "work", directory: directory).tabs[0].panes[0]
    _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))
    XCTAssertTrue(pane.bindAgentSession(firstID, starting: true))
    XCTAssertEqual(pane.restorableAgentSession?.sessionID, firstID)

    let next = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "codex", store: store))
    XCTAssertNil(pane.restorableAgentSession)
    XCTAssertTrue(pane.bindAgentSession(secondID, starting: false))
    XCTAssertEqual(pane.restorableAgentSession?.sessionID, secondID)
    XCTAssertTrue(pane.endAgent(next.identity, generation: next.generation, store: store))
    XCTAssertNil(pane.restorableAgentSession)

    _ = try XCTUnwrap(pane.registerAgent(
      pid: getpid(), agent: "codex", store: store, manualGroupIsForeground: { true }))
    XCTAssertTrue(pane.bindAgentSession(firstID, starting: false))
    XCTAssertNil(pane.restorableAgentSession)
  }

  func testSameDirectorySplitsResumeTheirOwnConversationsAfterRoundTrip() throws {
    let store = WindowsStore()
    let tab = store.createWindow().createSession(name: "work", directory: directory).tabs[0]
    tab.splitActivePane(direction: .horizontal)
    let ids = [firstID, secondID]
    for (pane, id) in zip(tab.panes, ids) {
      _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "codex", store: store))
      XCTAssertTrue(pane.bindAgentSession(id, starting: false))
      store.record(.agent("codex", id == firstID ? .needsInput : .working), paneID: pane.id, viewed: false)
    }

    let data = try JSONEncoder().encode(store.takeSnapshot())
    let restored = WindowsStore()
    restored.restore(from: try JSONDecoder().decode(WorkspaceSnapshot.self, from: data), config: RestoreConfig())
    let window = try XCTUnwrap(restored.pendingRestoreStates.first)
    let panes = window.sessions[0].tabs[0].panes
    XCTAssertEqual(panes.map(\.id), tab.panes.map(\.id))
    for (pane, id) in zip(panes, ids) {
      XCTAssertEqual(pane.directory, directory)
      XCTAssertEqual(pane.command, #""$MISTTY_BIN_DIR/codex" resume \#(id) --no-daemon"#)
      XCTAssertFalse(pane.useCommandField)
      XCTAssertFalse(pane.execInitialInput)
      XCTAssertNil(pane.agentLaunch)
      XCTAssertNil(pane.attention.status)
      XCTAssertFalse(pane.attention.unread)
    }

    restored.registerRestoredWindow(window)
    let next = WindowsStore()
    next.restore(from: restored.takeSnapshot(), config: RestoreConfig())
    let unopened = try XCTUnwrap(next.pendingRestoreStates.first).sessions[0].tabs[0]
    XCTAssertEqual(unopened.panes.map(\.command), panes.map(\.command))
  }

  func testReviewBeforeAgentStartsSurvivesAnotherRestore() throws {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(name: "work", directory: directory).tabs[0].panes[0]
    _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "codex", store: store))
    XCTAssertTrue(pane.bindAgentSession(firstID, starting: false))
    store.record(.agent("codex", .done), paneID: pane.id, viewed: false)

    let restored = WindowsStore()
    restored.restore(from: store.takeSnapshot(), config: RestoreConfig())
    restored.registerRestoredWindow(try XCTUnwrap(restored.pendingRestoreStates.first))
    XCTAssertEqual(restored.attentionRows.map(\.id), [pane.id])
    restored.record(.review, paneID: pane.id, viewed: true)

    let next = WindowsStore()
    next.restore(from: restored.takeSnapshot(), config: RestoreConfig())
    next.registerRestoredWindow(try XCTUnwrap(next.pendingRestoreStates.first))
    XCTAssertEqual(next.windows[0].sessions[0].tabs[0].sidebarAgentStatus, .idle)
    XCTAssertEqual(next.attentionCounts, AttentionCounts(idle: 1))
    XCTAssertTrue(next.attentionRows.isEmpty)
  }

  func testReopeningWindowResumesOnlyCurrentClaudeSession() throws {
    let store = WindowsStore()
    let window = store.createWindow()
    let pane = window.createSession(name: "work", directory: directory).tabs[0].panes[0]
    _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))
    XCTAssertTrue(pane.bindAgentSession(firstID, starting: true))
    pane.endAgentSession(store: store)
    let ended = WindowsStore()
    ended.restore(from: store.takeSnapshot(), config: RestoreConfig())
    XCTAssertNil(ended.pendingRestoreStates[0].sessions[0].tabs[0].panes[0].command)

    XCTAssertTrue(pane.bindAgentSession(secondID, starting: true))
    XCTAssertFalse(pane.bindAgentSession(firstID, starting: false))
    store.closeWindow(window)
    let id = try XCTUnwrap(store.reopenMostRecentClosed())
    let reopened = try XCTUnwrap(store.window(byId: id)).sessions[0].tabs[0].panes[0]
    XCTAssertEqual(reopened.command, #""$MISTTY_BIN_DIR/claude" --resume \#(secondID)"#)
  }
}
