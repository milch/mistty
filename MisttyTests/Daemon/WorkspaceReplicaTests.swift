import AppKit
@testable import Mistty
import MisttyShared
import XCTest

@MainActor
final class WorkspaceReplicaTests: XCTestCase {
  private let directory = URL(filePath: "/private/tmp")

  func testCommandFailuresHaveFeedbackWithoutRetry() async throws {
    let model = WorkspaceModel(home: directory)
    let replica = WorkspaceReplica()
    var commands: [WorkspaceRequest] = []
    try replica.attach(model.generated(.createWindow())) { event in
      if case .command(let command) = event { commands.append(command) }
      return true
    }
    replica.enqueue(.closeWindow(1))
    try replica.reject(XCTUnwrap(commands.first).id, error: .invalidOperation)
    XCTAssertNotNil(replica.commandMessage)
    XCTAssertEqual(commands.count, 1)
    let rejection = replica.commandMessage
    for _ in 0...64 { replica.enqueue(.createWindow()) }
    XCTAssertNotNil(replica.commandMessage)
    XCTAssertNotEqual(rejection, replica.commandMessage)
    XCTAssertEqual(commands.count, 2)
  }

  func testSidebarTabSessionAndPopupIntentsUseDaemonState() async throws {
    let model = WorkspaceModel(home: directory)
    let initial = try model.generated(.createWindow())
    let replica = WorkspaceReplica()
    let store = WindowsStore(replica: replica)
    var requests: [WorkspaceRequest] = []
    replica.onChange = { [weak store] in store?.project($0) }
    try replica.attach(initial) { control in
      if case .command(let request) = control { requests.append(request) }
      return true
    }
    func accept(_ expected: WorkspaceCommand, line: UInt = #line) throws {
      XCTAssertEqual(requests.map(\.command), [expected], line: line)
      guard !requests.isEmpty else { return }
      try replica.apply(model.execute(requests.removeFirst()))
      XCTAssertTrue(requests.isEmpty, line: line)
    }

    let window = try XCTUnwrap(store.activeWindow)
    window.startSession(name: "ssh", directory: directory, sshCommand: "ssh example")
    XCTAssertTrue(window.sessions.isEmpty)
    try accept(.createSession(window: window.id, name: "ssh", directory: directory, sshCommand: "ssh example"))
    let session = try XCTUnwrap(window.activeSession)
    session.rename("new")
    try accept(.renameSession(session.id, "new"))
    XCTAssertEqual(session.customName, "new")
    session.addTab(exec: session.sshCommand)
    try accept(.createTab(session: session.id, exec: "ssh example"))
    let tab = try XCTUnwrap(session.activeTab)
    tab.rename("title")
    try accept(.renameTab(tab.id, "title"))
    session.moveTabs(from: [1], to: 0)
    try accept(.reorderTabs(session: session.id, ids: [2, 1]))
    XCTAssertTrue(session.tabs.first === tab)
    let popup = PopupDefinition(name: "test", command: "/bin/cat")
    session.togglePopup(definition: popup)
    try accept(.togglePopup(session: session.id, definition: popup))
    let visible = try XCTUnwrap(session.activePopup)
    XCTAssertTrue(visible.pane.isDaemonBacked)
    session.hideActivePopup()
    try accept(.hidePopup(visible.id))
    XCTAssertNil(session.activePopup)
    XCTAssertTrue(session.popups.first === visible)
    session.closePopup(visible)
    try accept(.closePopup(visible.id))
    XCTAssertTrue(session.popups.isEmpty)
    session.closeTab(tab)
    try accept(.closeTab(tab.id))
    let pane = try XCTUnwrap(session.activeTab?.activePane)
    session.activeTab?.closePane(pane)
    try accept(.closePane(pane.identity))
    XCTAssertTrue(window.sessions.isEmpty)
  }

  func testEndAllRequiresTheMatchingEpochAndExactConfirmation() async throws {
    let epoch = UUID()
    let status = DaemonStatus(epoch: epoch, revision: 82, windows: 1, panes: 4, pid: 501)
    let emptyWindow = DaemonStatus(epoch: epoch, revision: 83, windows: 1, panes: 0, pid: 501)
    let empty = DaemonStatus(epoch: epoch, revision: 84, windows: 0, panes: 0, pid: 501)
    var prompts: [String] = []
    func cancel(_ alert: NSAlert) -> NSApplication.ModalResponse {
      prompts.append(alert.informativeText)
      XCTAssertEqual(alert.buttons.first?.title, "Cancel")
      XCTAssertEqual(alert.buttons.last?.title, "Quit and End All Sessions")
      return .alertFirstButtonReturn
    }

    XCTAssertThrowsError(try AppDelegate.confirmEndAll(status, epoch: UUID(), present: cancel))
    XCTAssertTrue(prompts.isEmpty)
    XCTAssertNil(try AppDelegate.confirmEndAll(status, epoch: epoch, present: cancel))
    XCTAssertTrue(prompts.first?.contains("4 panes") == true)
    XCTAssertNil(try AppDelegate.confirmEndAll(emptyWindow, epoch: epoch, present: cancel))
    XCTAssertEqual(try AppDelegate.confirmEndAll(empty, epoch: epoch, present: cancel), empty)
    XCTAssertEqual(prompts.count, 2)
    let accepted = try AppDelegate.confirmEndAll(status, epoch: epoch) { _ in .alertSecondButtonReturn }
    XCTAssertEqual(accepted, status)
  }

  func testDelayedFocusAcknowledgementPreservesLatestWindow() async throws {
    let model = WorkspaceModel(home: directory)
    try model.generated(.createWindow())
    let initial = try model.generated(.createWindow())
    let replica = WorkspaceReplica()
    var presented: [NSWindow] = []
    let coordinator = WindowCoordinator(replica: replica, config: ConfigStore()) { window, key in
      if key { presented.append(window) }
    }
    defer { coordinator.quit() }
    var commands: [WorkspaceRequest] = []
    func send(_ control: GUIControl) -> Bool {
      if case .command(let request) = control { commands.append(request) }
      return true
    }
    try replica.attach(initial, write: send)
    let a = try XCTUnwrap(coordinator.store.trackedNSWindow(byId: 2)?.window)
    let b = try XCTUnwrap(coordinator.store.trackedNSWindow(byId: 1)?.window)
    func select(_ window: NSWindow) {
      coordinator.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
    }
    XCTAssertEqual(presented, [a])
    presented.removeAll()
    select(b)
    select(a)
    XCTAssertEqual(commands.map(\.command), [.focusWindow(1)])
    try replica.apply(model.execute(XCTUnwrap(commands.first)))
    XCTAssertFalse(presented.contains(b))
    XCTAssertEqual(commands.map(\.command), [.focusWindow(1), .focusWindow(2)])
    try replica.apply(model.execute(XCTUnwrap(commands.dropFirst().first)))
    XCTAssertEqual(model.state.activeWindowID, 2)
    XCTAssertFalse(presented.contains(b))

    select(b)
    presented.removeAll()
    try replica.reject(XCTUnwrap(commands.last).id, error: .invalidOperation)
    XCTAssertEqual(presented, [a])
    presented.removeAll()
    select(b)
    XCTAssertEqual(commands.count, 4)
    replica.disconnect()
    try replica.attach(WorkspaceChange(revision: model.revision, commandID: nil, state: model.state), write: send)
    XCTAssertEqual(presented, [a])
    presented.removeAll()
    select(b)
    XCTAssertEqual(commands.count, 5)
    try replica.apply(model.execute(XCTUnwrap(commands.last)))
    try replica.apply(model.generated(.focusWindow(2)))
    XCTAssertEqual(presented.last, a)
    XCTAssertEqual(commands.count, 5)
  }

  func testQuitAndExplicitClose() async throws {
    let model = WorkspaceModel(home: directory)
    try model.generated(.createWindow())
    let windowID = try XCTUnwrap(model.state.activeWindowID)
    let initial = try model.generated(.createWindow())
    let replica = WorkspaceReplica()
    let coordinator = WindowCoordinator(replica: replica, config: ConfigStore(), present: { _, _ in })
    var commands: [WorkspaceRequest] = []
    var resyncsAfterGap = 0
    try replica.attach(initial) { control in
      if case .command(let request) = control { commands.append(request) }
      if case .resync = control { resyncsAfterGap += 1 }
      return true
    }

    let window = try XCTUnwrap(coordinator.store.trackedNSWindow(byId: windowID)?.window)
    window.close()
    let commandsOnUnmount = commands
    try replica.apply(model.generated(.focusWindow(windowID)))
    let remounted = try XCTUnwrap(coordinator.store.trackedNSWindow(byId: windowID)?.window)
    remounted.performClose(nil)
    let explicitCloses = commands.compactMap { request -> Int? in
      if case .closeWindow(let id) = request.command { return id }
      return nil
    }
    XCTAssertTrue(coordinator.store.trackedNSWindow(byId: windowID)?.window === remounted)
    try replica.apply(model.execute(XCTUnwrap(commands.first)))
    try model.generated(.createWindow())
    let latest = try model.generated(.createWindow())
    try replica.apply(latest)
    try replica.apply(latest)
    try replica.replace(latest)
    let visibleWindowIDs = coordinator.store.trackedNSWindows.map(\.id).sorted()
    let expectedIDs = model.state.windows.map(\.id)
    XCTAssertEqual(commands.count, 1)
    commands.removeAll()
    coordinator.quit()
    let commandsOnQuit = commands
    XCTAssertEqual(commandsOnUnmount, [])
    XCTAssertEqual(commandsOnQuit, [])
    XCTAssertEqual(explicitCloses, [windowID])
    XCTAssertEqual(resyncsAfterGap, 1)
    XCTAssertEqual(visibleWindowIDs, expectedIDs)
  }

  func testAuthoritativeProjectionKeepsPaneOnMoveButReplacesReusedNumber() async throws {
    let model = WorkspaceModel(home: directory)
    try model.generated(.createWindow())
    let initial = try model.generated(.createSession(window: 1, name: "test", directory: directory))
    let replica = WorkspaceReplica()
    let store = WindowsStore(replica: replica)
    var requests: [WorkspaceRequest] = []
    replica.onChange = { [weak store] in store?.project($0) }
    try replica.attach(initial) { control in
      if case .command(let request) = control { requests.append(request) }
      return true
    }
    let state = try XCTUnwrap(store.activeWindow)
    let session = try XCTUnwrap(state.activeSession)
    let tab = try XCTUnwrap(session.activeTab)
    let pane = try XCTUnwrap(tab.activePane)
    XCTAssertNil(pane.surfaceViewIfLoaded)
    XCTAssertEqual(pane.identity, model.state.activePane?.identity)
    XCTAssertTrue(pane.surfaceView.isRemoteSurface)
    XCTAssertNil(pane.surfaceView.surface)
    tab.splitActivePane(direction: .horizontal)
    XCTAssertEqual(tab.panes.count, 1)
    try replica.apply(model.execute(XCTUnwrap(requests.first)))
    XCTAssertEqual(tab.panes.count, 2)
    try replica.apply(model.generated(.breakPane(pane.identity)))
    XCTAssertTrue(session.activeTab?.activePane === pane)
    try replica.apply(model.update(pane.identity, .title("editor")))
    XCTAssertEqual(session.activeTab?.title, "editor")
    XCTAssertTrue(store.activeWindow === state)
    XCTAssertTrue(state.activeSession === session)
    XCTAssertTrue(session.tabs.first === tab)
    replica.disconnect()
    session.closeTab(tab)
    XCTAssertEqual(requests.count, 1)
    let replacement = WorkspaceModel(home: directory)
    try replacement.generated(.createWindow())
    try replica.attach(replacement.generated(.createSession(window: 1, name: "new", directory: directory))) {
      _ in true
    }
    let newPane = try XCTUnwrap(store.activeWindow?.activePaneInfo()?.pane)
    XCTAssertEqual(newPane.id, pane.id)
    XCTAssertNotEqual(newPane.identity, pane.identity)
    XCTAssertNil(pane.surfaceViewIfLoaded)
  }
}
