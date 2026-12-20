import MisttyShared
import XCTest

@MainActor
final class WorkspaceServiceTests: XCTestCase {
    private func populated() throws -> WorkspaceModel {
        let model = WorkspaceModel()
        try model.send(.createWindow())
        try model.send(.createSession(window: 1, name: "src", directory: URL(filePath: "/src")))
        return model
    }

    func testSplitMoveCloseAndReopen() throws {
        let model = WorkspaceModel()
        var revisions = [model.revision]
        revisions.append(try model.send(.createWindow()).revision)
        revisions.append(try model.send(.createSession(
            window: 1, name: "src", directory: URL(filePath: "/src"))).revision)
        let original = try XCTUnwrap(model.state.activePane?.identity)
        let staleSplit = WorkspaceRequest(
            id: UUID(), baseRevision: model.revision, command: .split(original, .horizontal))
        revisions.append(try model.execute(staleSplit).revision)
        XCTAssertEqual(revisions, [0, 1, 2, 3])
        try model.send(.breakPane(original))
        let afterMove = try XCTUnwrap(model.state.activePane?.identity)
        XCTAssertEqual(afterMove.instance, original.instance)
        try model.send(.movePane(original, toTab: 1, direction: .vertical))
        XCTAssertEqual(model.state.activeSession?.tabs.count, 1)
        XCTAssertEqual(model.state.activePane?.identity, original)
        try model.send(.closeWindow(1))
        XCTAssertTrue(model.state.windows.isEmpty)
        try model.send(.reopenWindow)
        let reopened = try XCTUnwrap(model.state.activePane?.identity)
        XCTAssertEqual(reopened.id, original.id)
        XCTAssertNotEqual(reopened.instance, original.instance)
        XCTAssertThrowsError(try model.execute(staleSplit))
        XCTAssertThrowsError(try model.send(.closePane(original)))
        XCTAssertEqual(model.state.activePane?.identity, reopened)
    }

    func testSubscribersStartAtCurrentRevisionThenReceiveOrderedEvents() async throws {
        let model = WorkspaceModel()
        var first = model.subscribe().makeAsyncIterator()
        let request = WorkspaceRequest(id: UUID(), baseRevision: 0, command: .createWindow())
        let created = try model.execute(request)
        var second = model.subscribe().makeAsyncIterator()
        XCTAssertThrowsError(try model.execute(request)) { error in
            XCTAssertEqual(error as? WorkspaceError, .staleRevision(current: 1))
        }
        let closed = try model.generated(.closeWindow(1))
        let initial = await first.next()
        let event = await first.next()
        let last = await first.next()
        let snapshot = await second.next()
        let final = await second.next()
        XCTAssertEqual(initial, WorkspaceChange(revision: 0, commandID: nil, state: WorkspaceState()))
        XCTAssertEqual(event, created)
        XCTAssertEqual(event?.commandID, request.id)
        XCTAssertEqual(snapshot, WorkspaceChange(revision: 1, commandID: nil, state: created.state))
        XCTAssertEqual(last, closed)
        XCTAssertEqual(final, closed)
        XCTAssertEqual(closed.revision, 2)
        XCTAssertNil(closed.commandID)
    }

    func testSlowSubscriberEndsAfterContiguousPrefix() async throws {
        let model = WorkspaceModel()
        var slow = model.subscribe().makeAsyncIterator()
        for _ in 0..<40 { try model.send(.createWindow()) }
        for revision in 0..<32 {
            let event = await slow.next()
            XCTAssertEqual(event?.revision, UInt64(revision))
        }
        let end = await slow.next()
        XCTAssertNil(end)
        var fresh = model.subscribe().makeAsyncIterator()
        let snapshot = await fresh.next()
        XCTAssertEqual(snapshot?.revision, 40)
        XCTAssertEqual(snapshot?.state, model.state)
    }

    func testFailedPreparationRollsBackRevisionCountersAndClosedWindowStack() throws {
        enum Failure: Error { case spawn }
        let model = try populated()
        let revision = model.revision
        let original = model.state
        let request = WorkspaceRequest(id: UUID(), baseRevision: revision, command: .createTab(session: 1))
        XCTAssertThrowsError(try model.execute(request) { old, proposed in
            XCTAssertEqual(old, original)
            XCTAssertEqual(proposed.activePane?.id, 2)
            throw Failure.spawn
        })
        XCTAssertEqual(model.state, original)
        XCTAssertEqual(model.revision, revision)
        try model.execute(request)
        XCTAssertEqual(model.state.activePane?.id, 2)
        try model.send(.closeWindow(1))
        let reopen = WorkspaceRequest(id: UUID(), baseRevision: model.revision, command: .reopenWindow)
        XCTAssertThrowsError(try model.execute(reopen) { _, _ in throw Failure.spawn })
        try model.execute(reopen)
        XCTAssertEqual(model.state.activeWindowID, 2)
        XCTAssertEqual(model.state.activeSession?.id, 2)
        XCTAssertEqual(model.state.panes.map(\.id), [1, 2])
    }

    func testClosedWindowStackIsLIFOAndSkipsEmptyWindows() throws {
        let model = WorkspaceModel()
        for i in 1...11 {
            try model.send(.createWindow())
            try model.send(.createSession(window: i, name: String(i), directory: URL(filePath: "/src")))
            try model.send(.closeWindow(i))
        }
        try model.send(.createWindow())
        try model.send(.closeWindow(12))
        for i in (2...11).reversed() {
            XCTAssertTrue(model.state.canReopenWindow)
            try model.send(.reopenWindow)
            XCTAssertEqual(model.state.activeSession?.name, String(i))
        }
        XCTAssertFalse(model.state.canReopenWindow)
        XCTAssertThrowsError(try model.send(.reopenWindow))
        try model.send(.createSession(window: 22, name: "new", directory: URL(filePath: "/src")))
        XCTAssertEqual(model.state.activePane?.id, 12)
        XCTAssertEqual(model.state.activeTab?.id, 12)
    }

    func testSelectionReorderRenameAndCloseCascade() throws {
        let model = try populated()
        let original = try XCTUnwrap(model.state.activePane?.identity)
        try model.send(.createTab(session: 1))
        try model.send(.renameTab(2, "Logs"))
        try model.send(.reorderTabs(session: 1, ids: [2, 1]))
        XCTAssertEqual(model.state.activeTab?.displayTitle, "Logs")
        XCTAssertEqual(model.state.tabs.map(\.id), [2, 1])
        try model.send(.cycleTab(session: 1, forward: false))
        XCTAssertEqual(model.state.activeTab?.id, 1)
        try model.send(.createSession(window: 1, name: "other", directory: URL(filePath: "/other")))
        try model.send(.reorderSessions(window: 1, ids: [2, 1]))
        XCTAssertEqual(model.state.sessions.map(\.id), [2, 1])
        XCTAssertThrowsError(try model.send(.reorderSessions(window: 1, ids: [2, 2])))
        try model.send(.cycleSession(window: 1, forward: true))
        XCTAssertEqual(model.state.activeSession?.id, 1)
        try model.send(.createWindow(sidebarVisible: false))
        try model.send(.focusPane(original))
        XCTAssertEqual(model.state.activeWindowID, 1)
        XCTAssertEqual(model.state.activePane?.identity, original)
        try model.send(.closePane(original))
        XCTAssertEqual(model.state.activeTab?.id, 2)
        try model.send(.closeTab(2))
        XCTAssertEqual(model.state.activeSession?.id, 2)
        try model.send(.closeSession(2))
        XCTAssertNil(model.state.activeSession)
        try model.send(.closeWindow(1))
        XCTAssertEqual(model.state.activeWindowID, 2)
        XCTAssertFalse(try XCTUnwrap(model.state.activeWindow?.sidebarVisible))
    }

    func testReparentChangesFutureTabsButPreservesExistingDirectories() throws {
        let model = try populated()
        let old = URL(filePath: "/src")
        let new = URL(filePath: "/project")
        try model.send(.reparentSession(1, new))
        XCTAssertEqual(model.state.activeSession?.name, "project")
        let original = try XCTUnwrap(model.state.activePane?.identity)
        try model.send(.split(original, .vertical))
        XCTAssertEqual(model.state.panes.map(\.directory), [old, old])
        try model.send(.createTab(session: 1))
        XCTAssertEqual(model.state.activePane?.directory, new)
        try model.send(.renameSession(1, "Custom"))
        try model.send(.reparentSession(1, old))
        XCTAssertEqual(model.state.activeSession?.customName, "Custom")
        XCTAssertEqual(model.state.activeSession?.name, "project")
    }

    func testStandardLayoutPreservesSinglePaneZoom() throws {
        let model = try populated()
        let pane = try XCTUnwrap(model.state.activePane?.identity)
        try model.send(.toggleZoom(pane))
        try model.send(.standardLayout(tab: 1, layout: .mainHorizontal))
        XCTAssertEqual(model.state.activeTab?.zoomedPaneID, pane.id)
    }

    func testLayoutNavigationRatiosSwapAndZoom() throws {
        let model = try populated()
        let left = try XCTUnwrap(model.state.activePane?.identity)
        try model.send(.split(left, .horizontal))
        let right = try XCTUnwrap(model.state.activePane?.identity)
        let size = GridSize(columns: 50, rows: 20, pixelWidth: 400, pixelHeight: 320)
        try model.update(left, .geometry(size))
        try model.send(.resizeCells(left, cells: 10, along: .horizontal))
        XCTAssertEqual(model.state.activeTab?.layout.unitRect(of: left.id)?.width, 0.6)
        try model.send(.resize(left, delta: 0.15, along: .horizontal))
        XCTAssertEqual(model.state.activeTab?.layout.unitRect(of: left.id)?.width, 0.75)
        try model.send(.resizeDivider(left, right, delta: 0.4))
        XCTAssertEqual(model.state.activeTab?.layout.unitRect(of: left.id)?.width, 0.9)
        let wrong = PaneIdentity(id: right.id)
        XCTAssertThrowsError(try model.send(.resizeDivider(left, wrong, delta: 0.1)))
        try model.send(.navigate(right, .left))
        XCTAssertEqual(model.state.activePane?.identity, left)
        XCTAssertThrowsError(try model.send(.navigate(left, .left)))
        try model.send(.rotate(left))
        try model.send(.swap(left, .down))
        XCTAssertEqual(model.state.activeTab?.panes.map(\.identity), [right, left])
        try model.send(.toggleZoom(left))
        XCTAssertEqual(model.state.activeTab?.zoomedPaneID, left.id)
        try model.send(.standardLayout(tab: 1, layout: .mainHorizontal))
        XCTAssertNil(model.state.activeTab?.zoomedPaneID)
        XCTAssertEqual(model.state.activeTab?.layout.unitRect(of: right.id)?.width, 0.66)
        try model.send(.toggleZoom(left))
        try model.send(.closePane(left))
        XCTAssertNil(model.state.activeTab?.zoomedPaneID)
        XCTAssertEqual(model.state.activePane?.identity, right)
    }

    func testPopupVisibilityIdentityAndWireRoundTrip() throws {
        let model = try populated()
        try model.send(.reparentSession(1, URL(filePath: "/project")))
        let shell = PopupDefinition(name: "shell", command: "sh")
        let top = PopupDefinition(name: "top", command: "top", cwdSource: .session)
        try model.send(.togglePopup(session: 1, definition: shell))
        let popup = try XCTUnwrap(model.state.activeSession?.activePopup)
        XCTAssertEqual(popup.pane.directory.path, "/src")
        try model.send(.openPopup(session: 1, definition: top))
        XCTAssertEqual(model.state.activeSession?.activePopup?.pane.directory.path, "/project")
        try model.send(.hidePopup(popup.id))
        XCTAssertEqual(model.state.activeSession?.activePopup?.id, 2)
        try model.send(.openPopup(session: 1, definition: shell))
        XCTAssertEqual(model.state.activeSession?.activePopup, popup)
        try model.send(.togglePopup(session: 1, definition: shell))
        XCTAssertNil(model.state.activeSession?.activePopup)
        XCTAssertEqual(model.state.panes.count, 3)
        XCTAssertThrowsError(try model.send(.split(popup.pane.identity, .horizontal)))
        try model.send(.closePopup(2))
        let request = WorkspaceRequest(id: UUID(), baseRevision: model.revision,
                                       command: .split(try XCTUnwrap(model.state.activePane?.identity), .vertical))
        let decoded = try JSONDecoder().decode(WorkspaceRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded, request)
        let change = try model.execute(decoded)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceChange.self, from: JSONEncoder().encode(change)), change)
        try model.send(.closeWindow(1))
        try model.send(.reopenWindow)
        XCTAssertTrue(try XCTUnwrap(model.state.activeSession?.popups.isEmpty))
        XCTAssertEqual(model.state.panes.count, 2)
    }

    func testDaemonUpdatesInheritLiveDirectoryAndGeometryAndRejectOldIdentity() throws {
        let model = try populated()
        let pane = try XCTUnwrap(model.state.activePane?.identity)
        let cwd = URL(filePath: "/src/sub")
        let size = GridSize(columns: 105, rows: 38, pixelWidth: 840, pixelHeight: 608)
        let event = try model.update(pane, .directory(cwd))
        XCTAssertNil(event.commandID)
        XCTAssertEqual(event.revision, 3)
        try model.update(pane, .title("Shell title"))
        try model.update(pane, .geometry(size))
        XCTAssertEqual(model.state.activeTab?.displayTitle, "Shell title")
        try model.send(.split(pane, .vertical))
        XCTAssertEqual(model.state.activePane?.directory, cwd)
        XCTAssertEqual(model.state.activePane?.size, size)
        try model.send(.openPopup(session: 1, definition: PopupDefinition(name: "top", command: "top")))
        let popup = try XCTUnwrap(model.state.activeSession?.activePopup?.pane.identity)
        try model.update(popup, .geometry(size))
        XCTAssertEqual(model.state.activeSession?.activePopup?.pane.size, size)
        try model.send(.closeWindow(1))
        try model.send(.reopenWindow)
        let revision = model.revision
        XCTAssertThrowsError(try model.update(pane, .title("Stale")))
        XCTAssertThrowsError(try model.update(popup, .geometry(size)))
        XCTAssertEqual(model.revision, revision)
        XCTAssertNil(model.state.panes.first?.processTitle)
    }
}

private extension WorkspaceModel {
    @discardableResult
    func send(_ command: WorkspaceCommand) throws -> WorkspaceChange {
        try execute(WorkspaceRequest(id: UUID(), baseRevision: revision, command: command))
    }
}
