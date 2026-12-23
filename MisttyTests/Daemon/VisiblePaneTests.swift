import AppKit
@testable import Mistty
import MisttyShared
import XCTest

final class VisiblePaneTests: HeadlessCLIFixture {
  @MainActor
  func testRemoteShellSmartNavigationTracksForegroundEvenWithUnchangedTitle() async throws {
    try await checkForeground(executable: "ssh") { $0.isRunningNeovim && $0.isInRemoteShell }
  }

  @MainActor
  func testCopyModeTracksUnregisteredForegroundAgent() async throws {
    try await checkForeground(executable: "claude") { $0.hasForegroundScrollAgent }
  }

  @MainActor
  private func checkForeground(executable: String, matches: (MisttyPane) -> Bool) async throws {
    let paths = try start()
    let fixture = URL(filePath: paths.directory).appendingPathComponent(executable)
    try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: fixture)
    let signer = Process()
    DaemonFixture.isolate(signer, root: paths.directory)
    signer.executableURL = URL(filePath: "/usr/bin/codesign")
    signer.arguments = ["-fs", "-", fixture.path]
    signer.standardError = FileHandle.nullDevice
    try signer.run()
    signer.waitUntilExit()
    XCTAssertEqual(signer.terminationStatus, 0)
    try cli(paths, ["window", "create"])
    try cli(paths, ["session", "create", "--directory", paths.directory])
    let (welcome, socket) = try connectGUI(paths)
    let client = DaemonClient()
    let replica = WorkspaceReplica()
    let store = WindowsStore(replica: replica)
    replica.onChange = { [weak store] state in store?.project(state) }
    defer { client.disconnect() }
    try await client.attach(welcome: welcome, connection: socket, replica: replica)
    let pane = try XCTUnwrap(store.pane(byId: 1)?.pane)
    func wait(line: UInt = #line, _ ready: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(5)
      while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertTrue(ready(), line: line)
    }
    try cli(paths, ["pane", "run-command", #"printf '\033]2;nvim\007'; ./\#(executable) 3; /bin/sleep 5"#])
    try await wait { matches(pane) }
    try await wait { pane.isRunningNeovim && !matches(pane) }
    XCTAssertNil(pane.surfaceViewIfLoaded)
  }

  @MainActor
  func testSwitchHideAndReveal() async throws {
    let paths = try start()
    try cli(paths, ["window", "create"])
    var pids: [pid_t] = []
    for _ in 1...2 {
      try cli(paths, ["session", "create", "--exec", "sh -c 'stty -echo; echo ready-$$; exec cat'"])
      let grid = try grid(paths, containing: "ready-")
      let pid = grid.components(separatedBy: "ready-").last?.prefix(while: { $0.isNumber })
      pids.append(try XCTUnwrap(pid.flatMap { pid_t($0) }))
    }
    let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: URL(filePath: "/dev/null"), role: .gui)
    let welcome = try XCTUnwrap(launcher.connect())
    let replica = WorkspaceReplica()
    let client = DaemonClient()
    defer { client.disconnect() }
    var subscribed: Set<PaneIdentity> = []
    var reportsWhileUnfocused = 0
    replica.onShow = { pane in
      subscribed.insert(pane)
      return { subscribed.remove(pane) }
    }
    replica.onFocus = { _, _ in reportsWhileUnfocused += 1 }
    replica.onChange = { [weak replica] state in
      replica?.setVisible(state.windows.flatMap(\.visiblePanes))
    }
    try await client.attach(welcome: welcome, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
    let initial = replica.state.panes.map(\.identity)
    let visible = try XCTUnwrap(replica.state.activePane?.identity)
    let hidden = try XCTUnwrap(initial.first { $0 != visible })
    XCTAssertEqual(subscribed, [visible])
    let expectedText = "written-while-hidden"
    try cli(paths, ["pane", "run-command", expectedText, "--pane", String(hidden.id)])
    try await replica.send(.focusPane(hidden))
    let copyText = try grid(paths, containing: expectedText)
      .split(separator: "\n").first { $0.contains(expectedText) }.map(String.init)
    let spawnsOnReveal = Set(replica.state.panes.map(\.identity)).subtracting(initial).count
    XCTAssertEqual(spawnsOnReveal, 0)
    XCTAssertTrue(pids.allSatisfy { $0 > 0 && kill($0, 0) == 0 })
    XCTAssertEqual(subscribed, [hidden])
    XCTAssertEqual(replica.state.activePane?.identity, hidden)
    let store = WindowsStore(replica: replica)
    store.project(replica.state)
    store.reviewFocusedPane()
    XCTAssertEqual(reportsWhileUnfocused, 0)
    XCTAssertEqual(copyText, expectedText)
    replica.disconnect()
    XCTAssertTrue(subscribed.isEmpty)
  }

  @MainActor
  func testOnlyCurrentReadyReviewClearsBell() async throws {
    let paths = try start()
    try cli(paths, ["window", "create"])
    try cli(paths, ["session", "create", "--exec", #"sh -c 'printf "\a"; echo loaded; exec cat'"#])
    _ = try grid(paths, containing: "loaded")
    let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: URL(filePath: "/dev/null"), role: .gui)
    let welcome = try XCTUnwrap(launcher.connect())
    let replica = WorkspaceReplica()
    let client = DaemonClient()
    try await client.attach(welcome: welcome, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
    let watchdog = Task {
      try await Task.sleep(for: .seconds(5))
      client.disconnect()
    }
    defer { watchdog.cancel(); client.disconnect() }
    let pane = try XCTUnwrap(replica.state.activePane?.identity)
    let stream = try await client.subscribe(pane)
    for try await frame in stream {
      if case .snapshotEnd(let token) = frame.kind {
        let attachment = try XCTUnwrap(welcome.attachment)
        XCTAssertTrue(client.send(PaneFrame(cursor: frame.cursor, kind: .ready(attachment: attachment, token: token))))
        try await client.flushReady()
        break
      }
    }
    client.reportFocus(pane, through: 0)
    try await replica.send(.setSidebar(window: 1, visible: false))
    let displayed = try XCTUnwrap(replica.state.activePane)
    XCTAssertNotNil(displayed.bellSequence)
    XCTAssertGreaterThan(displayed.attention.sequence, 0)
    client.reportFocus(pane, through: displayed.attention.sequence)
    try await replica.send(.setSidebar(window: 1, visible: true))
    XCTAssertNil(replica.state.activePane?.bellSequence)
  }

  @MainActor
  func testSplitZoomAndPopup() async throws {
    let home = URL(filePath: "/private/tmp")
    let model = WorkspaceModel(home: home)
    try model.generated(.createWindow())
    try model.generated(.createSession(window: 1, name: "test", directory: home))
    let first = try XCTUnwrap(model.state.activePane?.identity)
    try model.generated(.split(first, .horizontal))
    let second = try XCTUnwrap(model.state.activePane?.identity)
    func visible() -> [PaneIdentity] { model.state.windows.flatMap(\.visiblePanes) }
    XCTAssertEqual(visible(), [first, second])
    try model.generated(.toggleZoom(second))
    XCTAssertEqual(visible(), [second])
    try model.generated(.openPopup(session: 1, definition: .init(name: "cat", command: "/bin/cat")))
    let overlay = try XCTUnwrap(model.state.activeSession?.activePopup)
    XCTAssertEqual(visible(), [second, overlay.pane.identity])
    try model.generated(.hidePopup(overlay.id))
    try model.generated(.toggleZoom(second))
    XCTAssertEqual(visible(), [first, second])
  }

  @MainActor
  func testPopupOwnsInputBeforeItsSurfaceArrives() async throws {
    let home = URL(filePath: "/private/tmp")
    let model = WorkspaceModel(home: home)
    try model.generated(.createWindow())
    let replica = WorkspaceReplica()
    let store = WindowsStore(replica: replica)
    replica.onChange = { [weak store] in store?.project($0) }
    try replica.attach(model.generated(.createSession(window: 1, name: "test", directory: home))) { _ in true }
    let window = try XCTUnwrap(store.activeWindow)
    let underlying = try XCTUnwrap(window.terminalInputPane)
    underlying.copyModeState = CopyModeState(rows: 24, cols: 80)
    XCTAssertTrue(window.copyModeInputPane === underlying)
    try replica.apply(model.generated(.openPopup(session: 1, definition: .init(name: "cat", command: "/bin/cat"))))
    let popup = try XCTUnwrap(window.activeSession?.activePopup)
    XCTAssertTrue(window.terminalInputPane === popup.pane)
    XCTAssertNil(popup.pane.surfaceViewIfLoaded)
    XCTAssertNil(window.copyModeInputPane)
    let view = underlying.surfaceView
    view.setMarkedText("ignored", selectedRange: .init(), replacementRange: .init())
    XCTAssertFalse(view.hasMarkedText())
    var attention = PaneAttention()
    attention.apply(.osc("status", "done"), viewed: false, sequence: 1)
    let identity = popup.pane.identity
    try replica.apply(model.update(identity, .attention(attention, nil)))
    let banner = try XCTUnwrap(NotificationService.daemonBanner(identity, in: store, viewed: nil))
    XCTAssertEqual(banner.title, "status")
    XCTAssertEqual(banner.body, "done")
    XCTAssertEqual(banner.threadID, "1")
    XCTAssertNil(banner.target)
    XCTAssertNil(NotificationService.daemonBanner(identity, in: store, viewed: popup.pane))
    XCTAssertNil(NotificationService.daemonBanner(PaneIdentity(id: identity.id), in: store, viewed: nil))
    try replica.apply(model.generated(.hidePopup(popup.id)))
    XCTAssertTrue(window.terminalInputPane === underlying)
    XCTAssertTrue(window.copyModeInputPane === underlying)
    XCTAssertTrue(underlying.isCopyModeActive)
  }

  @MainActor
  func testHiddenPaneRejectsClipboardAndLatePrompt() async throws {
    let attachment = UUID()
    let pane = PaneIdentity(id: 1)
    let process = try JSONDecoder().decode(ClipboardProcess.self, from: Data(
      #"{"pid":21,"group":21,"seconds":42,"microseconds":1,"executable":"fixture"}"#.utf8))
    var visible = true
    var completion: ((DaemonClient.Clipboard.Choice) -> Void)?
    var replies: [ClipboardDecision] = []
    let clipboard = DaemonClient.Clipboard(attachment: attachment, config: { MisttyConfig() },
      visible: { $0 == pane && visible },
      read: { XCTFail("Stale read"); return nil }, write: { _ in XCTFail("Stale write") },
      prompt: { _, finish in completion = finish; return nil }, reply: { replies.append($0.decision) })
    func request(_ operation: ClipboardRequest.Operation) -> ClipboardRequest.Key {
      let request = ClipboardRequest(attachment: attachment, pane: pane, session: 1,
                                     process: process, operation: operation)
      clipboard.receive(.request(request))
      return request.key
    }
    let read = request(.read(text: true, list: false))
    let write = request(.write(Data("private".utf8)))
    visible = false
    clipboard.hide(pane)
    try XCTUnwrap(completion)(.allowSession)
    clipboard.receive(.finished(read, accepted: true))
    clipboard.receive(.finished(write, accepted: true))
    _ = request(.write(Data("hidden".utf8)))
    XCTAssertEqual(replies.suffix(2), [.deny, .deny])
  }

  @MainActor
  func testMalformedSnapshotCanReattach() async throws {
    let replica = WorkspaceReplica()
    let bad = WorkspaceChange(revision: 1, commandID: UUID(), state: WorkspaceState())
    XCTAssertThrowsError(try replica.attach(bad) { _ in true })
    XCTAssertFalse(replica.isAttached)
    try replica.attach(WorkspaceChange(revision: 1, commandID: nil, state: WorkspaceState())) { _ in true }
    XCTAssertTrue(replica.isReady)
  }
}
