import CryptoKit
import XCTest

@testable import Mistty
@testable import MisttyShared

@MainActor
final class ProgramResumeTests: XCTestCase {
  func testRestoresThroughHelperWithoutPuttingArgumentsInShellInput() throws {
    let json = try JSONSerialization.data(withJSONObject: [
      "id": 4, "currentWorkingDirectory": "file:///var",
      "programResume": ["uid": getuid(), "argv": ["nvim", "$(echo secret)", ""], "cwd": "/tmp"],
    ])
    let snapshot = try JSONDecoder().decode(PaneSnapshot.self, from: json)
    var panes: [Int: MisttyPane] = [:]
    var maxID = 0
    _ = WindowsStore.restoreLayoutNode(
      .leaf(pane: snapshot), config: RestoreConfig(), panes: &panes, maxPaneID: &maxID)
    let pane = try XCTUnwrap(panes[4])
    XCTAssertEqual(pane.currentWorkingDirectory?.path, "/tmp")
    XCTAssertTrue(pane.command?.hasSuffix(" resume-program") == true)
    XCTAssertFalse(pane.command?.contains("secret") == true)
    XCTAssertFalse(pane.useCommandField)
    XCTAssertFalse(pane.execInitialInput)
  }

  func testPublishedVectorsAndClear() throws {
    var reports = ProgramResumeReports(token: "dummy-token-replace-me")
    let report = try XCTUnwrap(reports.parse(Data((
      "pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt"
      + ":mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b"
    ).utf8), now: 1795543200))
    XCTAssertEqual(report.pid, 74877)
    XCTAssertEqual(report.record?.argv, ["nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim"])
    let clear = try XCTUnwrap(reports.parse(Data((
      "pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93"
    ).utf8), now: 1795543200))
    XCTAssertNil(clear.record)
  }

  private func signed(_ body: String, token: String = "test") -> Data {
    let mac = SHA256.hash(data: Data("\(body):\(token)".utf8)).map { String(format: "%02x", $0) }.joined()
    return Data("\(body):mac=\(mac)".utf8)
  }

  func testIgnoresUnauthenticatedStaleAndOutOfOrderReportsPerOwner() {
    var reports = ProgramResumeReports(token: "test")
    let valid = "pid=4:time=100:argv=YQ"
    XCTAssertNil(reports.parse(signed(valid, token: "other"), now: 100))
    XCTAssertNil(reports.parse(signed(valid).dropLast(), now: 100))
    XCTAssertNil(reports.parse(signed(valid), now: 161))
    XCTAssertNil(reports.parse(signed(valid), now: 39))
    XCTAssertNil(reports.parse(signed("pid=4:time=0100:clear=1"), now: 100))
    XCTAssertNil(reports.parse(signed("pid=4:argv=YQ"), now: 100))
    XCTAssertEqual(reports.parse(signed(valid), now: 160)?.record?.argv, ["a"])
    XCTAssertNil(reports.parse(signed("pid=4:time=99:clear=1"), now: 100))
    XCTAssertNotNil(reports.parse(signed("pid=5:time=99:clear=1"), now: 100))
    XCTAssertNotNil(reports.parse(signed("pid=4:time=101:clear=1"), now: 100))
    XCTAssertNil(reports.parse(signed(valid), now: 100))
  }

  func testAuthenticatedInvalidReportsRemoveOnlyTheirOwner() throws {
    var reports = ProgramResumeReports(token: "test")
    for fields in [
      "argv=", "argv=YQ==,Cg==", "argv=YQ,/w==", "argv=YQ,woA=", "argv=YQ,fw",
      "argv=YQ=", "argv=YQ===", "argv=YQ_:cwd=Lw", "argv=Li9ydW4=", "argv=LXg=", "argv=Qzp4",
      "argv=YQ:cwd=eA", "argv=YQ:clear=1", "argv=YQ:need=unknown", "argv=YQ:need=",
      "argv=YQ:argv=Yg", "argv=YQ:bad", "argv=YQ:BAD=1", "argv=YQ:x=*", "clear=0",
      "argv=YQ:time=100", "argv=YQ:mac=1", "argv=YQ:", "x=1",
      "argv=YQ" + String(repeating: ",", count: 64),
    ] {
      let result = try XCTUnwrap(reports.parse(signed("pid=42:time=100:\(fields)"), now: 100), fields)
      XCTAssertEqual(result.pid, 42)
      XCTAssertNil(result.record, fields)
    }
  }

  func testUnknownOptionalKeysAndLiteralArgumentsAtLimit() {
    var reports = ProgramResumeReports(token: "test")
    let fields = "time=100:future=x-_:argv=L2Jpbi9scw,,JCh4KQ==,4pyT" + String(repeating: ",", count: 60)
    let body = signed("\(fields):cwd=L3RtcA:need=cwd,argv:pid=4")
    let record = reports.parse(body, now: 100)?.record
    XCTAssertEqual(record?.argv, ["/bin/ls", "", "$(x)", "✓"] + Array(repeating: "", count: 60))
    XCTAssertEqual(record?.cwd, "/tmp")
  }

  func testPaneRoundTripAndOwnerScopedRemoval() throws {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(name: "work", directory: URL(filePath: "/")).tabs[0].panes[0]
    let token = try XCTUnwrap(pane.programResume.start())
    XCTAssertNotNil(token.wholeMatch(of: /[A-Za-z0-9_-]{22,64}/))
    XCTAssertNotEqual(token, MisttyPane(id: 2).programResume.start())
    let time = Int(Date().timeIntervalSince1970)
    func send(_ fields: String, pid: pid_t = getpid(), group: pid_t = getpgrp()) {
      pane.programResume.receive(signed("pid=\(pid):time=\(time):\(fields)", token: token), foregroundPgid: group)
    }
    send("argv=YQ", group: -1)
    XCTAssertNil(pane.programResume.record)
    send("argv=YQ,,Yg:cwd=L3RtcA")
    send("clear=1", pid: getppid())
    XCTAssertEqual(pane.programResume.record?.argv, ["a", "", "b"])
    let data = try JSONEncoder().encode(store.takeSnapshot(includeProgramResume: true))
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(token))
    let restored = WindowsStore()
    restored.restore(from: try JSONDecoder().decode(WorkspaceSnapshot.self, from: data), config: RestoreConfig())
    let restoredPane = try XCTUnwrap(restored.pendingRestoreStates.first).sessions[0].tabs[0].panes[0]
    XCTAssertEqual(restoredPane.programResume.takePending()?.argv, ["a", "", "b"])
    XCTAssertNil(restoredPane.programResume.takePending())
    XCTAssertNil(pane.programResume.takePending())
    send("argv=YQ:need=future")
    XCTAssertNil(pane.programResume.record)
    send("argv=YQ")
    send("clear=1")
    XCTAssertNil(pane.programResume.record)
  }

  func testRestoreSkipsWrongUIDMissingExplicitDirectoryAndOptOut() throws {
    let config = try MisttyConfig.parse("[restore]\nprogram-resume = false").restore
    XCTAssertFalse(config.programResume)
    let record = ProgramResumeSnapshot(uid: getuid(), argv: ["vim"], cwd: "/tmp")
    for (candidate, settings) in [
      (record, config),
      (ProgramResumeSnapshot(uid: getuid() + 1, argv: ["vim"]), RestoreConfig()),
      (ProgramResumeSnapshot(uid: getuid(), argv: ["vim"], cwd: "/missing-\(UUID())"), RestoreConfig()),
    ] {
      var panes: [Int: MisttyPane] = [:]
      var maxID = 0
      _ = WindowsStore.restoreLayoutNode(
        .leaf(pane: PaneSnapshot(id: 1, programResume: candidate)), config: settings, panes: &panes, maxPaneID: &maxID)
      XCTAssertNil(panes[1]?.command)
    }
  }

  func testPendingCommandIsOnlyDeliveredOnceToTheRestoredInstance() async throws {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(name: "work", directory: URL(filePath: "/")).tabs[0].panes[0]
    let record = ProgramResumeSnapshot(uid: getuid(), argv: ["example", "", "$(echo hello)"])
    _ = pane.programResume.prepare(record)
    let service = MisttyIPCService(windowsStore: store)
    func request(_ instance: UUID) async -> Data? {
      await withCheckedContinuation { continuation in
        IPCListener.dispatch(
          service: service, method: "takeProgramResume",
          params: ["paneId": pane.id, "instance": instance.uuidString]
        ) { data, _ in continuation.resume(returning: data) }
      }
    }
    let stale = await request(UUID())
    XCTAssertNil(stale)
    let first = await request(pane.identity.instance)
    let received = try JSONDecoder().decode(ProgramResumeSnapshot.self, from: XCTUnwrap(first))
    XCTAssertEqual(received, record)
    let replay = await request(pane.identity.instance)
    XCTAssertNil(replay)
  }

  func testOwnerExitExpiresRecordAfterShutdownGracePeriod() async throws {
    let child = Process()
    child.executableURL = URL(filePath: "/bin/sleep")
    child.arguments = ["10"]
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    let pid = child.processIdentifier
    let state = ProgramResume()
    let token = try XCTUnwrap(state.start())
    let body = "pid=\(pid):time=\(Int(Date().timeIntervalSince1970)):argv=YQ"
    state.receive(signed(body, token: token), foregroundPgid: getpgid(pid))
    XCTAssertEqual(state.record?.argv, ["a"])
    let changed = expectation(description: "owner exited")
    _ = withObservationTracking { state.record } onChange: { changed.fulfill() }
    child.terminate()
    child.waitUntilExit()
    XCTAssertNotNil(state.record)
    await fulfillment(of: [changed], timeout: 4)
    XCTAssertNil(state.record)
  }

  func testDebugAndReopenedWindowsExcludeSavedResumeArguments() async throws {
    let store = WindowsStore()
    let window = store.createWindow()
    let pane = window.createSession(name: "work", directory: URL(filePath: "/")).tabs[0].panes[0]
    let record = ProgramResumeSnapshot(uid: getuid(), argv: ["example", "private-session"])
    _ = pane.programResume.prepare(record)
    let service = MisttyIPCService(windowsStore: store)
    let debug: Data? = await withCheckedContinuation { continuation in
      service.getStateSnapshot { data, _ in continuation.resume(returning: data) }
    }
    XCTAssertFalse(String(decoding: try XCTUnwrap(debug), as: UTF8.self).contains("private-session"))
    XCTAssertEqual(pane.programResume.record, record)
    store.closeWindow(window)
    _ = store.reopenMostRecentClosed()
    let reopened = try XCTUnwrap(store.pendingRestoreStates.first).sessions[0].tabs[0].panes[0]
    XCTAssertNil(reopened.command)
    XCTAssertNil(reopened.programResume.record)
  }

  func testAuthenticatedMalformedDataAndLimits() throws {
    var reports = ProgramResumeReports(token: "test")
    let base = "pid=4:time=100:argv=YQ:pad="
    let exact = base + String(repeating: "a", count: 2048 - 9 - 69 - base.utf8.count)
    XCTAssertEqual(reports.parse(signed(exact), now: 100)?.record?.argv, ["a"])
    XCTAssertNil(reports.parse(signed(exact + "12345"), now: 100))
    let badClear = try XCTUnwrap(reports.parse(signed("pid=4:time=102:cwd=Lwo=:clear=1"), now: 100))
    XCTAssertNil(badClear.record)
    XCTAssertNotNil(reports.parse(signed("pid=4:time=101:argv=YQ"), now: 100)?.record)
  }
}
