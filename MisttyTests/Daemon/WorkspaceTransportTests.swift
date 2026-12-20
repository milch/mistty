import Darwin
@testable import Mistty
import MisttyShared
import XCTest

@MainActor
final class WorkspaceTransportTests: XCTestCase {
    private func fixture() throws -> (String, DaemonLauncher) {
        let root = "/private/tmp/mistty-\(UUID())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let helper = Bundle(for: DaemonFixture.self).bundleURL.deletingLastPathComponent().appendingPathComponent("misttyd")
        let launcher = DaemonLauncher(fixtureRoot: root, helper: helper, role: .gui)
        addTeardownBlock {
            if let status = try? launcher.status() { try? launcher.stop(status) }
            try FileManager.default.removeItem(atPath: root)
        }
        return (root, launcher)
    }

    func testNegotiatedSocketDeliversInitialState() async throws {
        let (_, launcher) = try fixture()
        let welcome = try await launcher.connectOrStart(.CLI)
        XCTAssertNotNil(welcome.attachment)
        let connection = try XCTUnwrap(launcher.takeConnection())
        defer { try? connection.close() }
        let channel = try AttachmentChannel<GUIControl, DaemonControl>(socket: connection)
        guard case .control(.snapshot(let initial)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Expected a snapshot")
        }
        XCTAssertEqual(initial, WorkspaceChange(revision: 1, commandID: nil, state: WorkspaceState()))

        let request = WorkspaceRequest(id: UUID(), baseRevision: 1, command: .createWindow())
        XCTAssertTrue(channel.enqueue(.control(.command(request))))
        guard case .control(.change(let accepted)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Missing command acknowledgment")
        }
        XCTAssertEqual(accepted.commandID, request.id)
        XCTAssertEqual(accepted.revision, 2)
        XCTAssertEqual(accepted.state.windows.map(\.id), [1])
    }

    private func createWindowWithCLI(_ root: String) throws {
        let cli = Process()
        cli.executableURL = Bundle(for: DaemonFixture.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("MisttyCLI")
        cli.environment = ["MISTTY_FIXTURE_ROOT": root, "MISTTY_SOCKET": DaemonPaths(fixtureRoot: root).cli]
        cli.arguments = ["window", "create"]
        cli.standardOutput = FileHandle.nullDevice
        try cli.run()
        cli.waitUntilExit()
        XCTAssertEqual(cli.terminationStatus, 0)
    }

    func testCLIInterleavingRejectsStaleCloseAndResubscribes() async throws {
        let (root, launcher) = try fixture()
        _ = try await launcher.connectOrStart(.CLI)
        let connection = try XCTUnwrap(launcher.takeConnection())
        let channel = try AttachmentChannel<GUIControl, DaemonControl>(socket: connection)
        defer { channel.disconnect() }
        guard case .control(.snapshot(let initial)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Missing initial snapshot")
        }
        try createWindowWithCLI(root)
        guard case .control(.change(let updated)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Missing CLI mutation")
        }
        XCTAssertNil(updated.commandID)
        let id = try XCTUnwrap(updated.state.activeWindowID)
        let stale = WorkspaceRequest(id: UUID(), baseRevision: initial.revision, command: .closeWindow(id))
        XCTAssertTrue(channel.enqueue(.control(.command(stale))))
        guard case .control(.rejected(let rejected, let error)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Expected stale rejection")
        }
        XCTAssertEqual(rejected, stale.id)
        XCTAssertEqual(error, .staleRevision(current: updated.revision))
        XCTAssertTrue(channel.enqueue(.control(.resync)))
        guard case .control(.snapshot(let replacement)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Expected a fresh snapshot")
        }
        XCTAssertEqual(replacement, updated)
        let fresh = WorkspaceRequest(id: UUID(), baseRevision: updated.revision, command: .closeWindow(id))
        XCTAssertTrue(channel.enqueue(.control(.command(fresh))))
        guard case .control(.change(let closed)) = try channel.read(deadline: .now() + 2) else {
            return XCTFail("Missing close")
        }
        XCTAssertEqual(closed.commandID, fresh.id)
        XCTAssertEqual(closed.state.windows.count, 0)
    }

    func testMetadataDoesNotInvalidateAnEdit() async throws {
        let (root, launcher) = try fixture()
        _ = try await launcher.connectOrStart(.CLI)
        let connection = try XCTUnwrap(launcher.takeConnection())
        let channel = try AttachmentChannel<GUIControl, DaemonControl>(socket: connection)
        defer { channel.disconnect() }
        func readChange() throws -> WorkspaceChange {
            switch try channel.read(deadline: .now() + 3) {
            case .control(.snapshot(let change)), .control(.change(let change)): return change
            default: throw DaemonFixture.Failure.missingFrame
            }
        }
        let create = WorkspaceRequest(id: UUID(), baseRevision: try readChange().revision, command: .createWindow())
        XCTAssertTrue(channel.enqueue(.control(.command(create))))
        let window = try readChange()
        let start = WorkspaceRequest(id: UUID(), baseRevision: window.revision, command:
            .createSession(window: 1, name: "fixture", directory: URL(filePath: root),
                           exec: #"/bin/sh -c 'printf "\033]2;updated\007"; exec /bin/sleep 10'"#))
        XCTAssertTrue(channel.enqueue(.control(.command(start))))
        let session = try readChange()
        let metadata = try readChange()
        XCTAssertEqual(metadata.state.activePane?.processTitle, "updated")
        let edit = WorkspaceRequest(id: UUID(), baseRevision: session.revision, command: .setSidebar(window: 1, visible: false))
        XCTAssertTrue(channel.enqueue(.control(.command(edit))))
        let edited = try readChange()
        XCTAssertEqual(edited.commandID, edit.id)
        XCTAssertEqual(edited.state.activeWindow?.sidebarVisible, false)
    }

    func testCommandsAreSerializedAndAcknowledgedInOrder() async throws {
        let (_, launcher) = try fixture()
        let welcome = try await launcher.connectOrStart(.CLI)
        let replica = WorkspaceReplica()
        let client = DaemonClient()
        defer { client.disconnect() }
        try await client.attach(welcome: welcome, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
        XCTAssertEqual(replica.revision, 1)
        var acknowledged: [Int] = []
        try await replica.send(.createWindow())
        for i in 0..<20 {
            replica.enqueue(.setSidebar(window: 1, visible: i.isMultiple(of: 2))) { result in
                if case .success = result { acknowledged.append(i) }
            }
        }
        try await replica.send(.createWindow())
        XCTAssertEqual(acknowledged, Array(0..<20))
        XCTAssertEqual(replica.revision, 23)
        XCTAssertEqual(replica.state.windows.map(\.sidebarVisible), [false, true])
    }

    func testGapRequestsOnlyOneReplacementAndDisconnectDoesNotReplayPendingClose() async throws {
        let (_, launcher) = try fixture()
        let welcome = try await launcher.connectOrStart(.CLI)
        let client = DaemonClient()
        let replica = WorkspaceReplica()
        defer { client.disconnect() }
        try await client.attach(welcome: welcome, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
        try await replica.send(.createWindow())
        let gap = WorkspaceChange(revision: 5, commandID: nil, state: WorkspaceState())
        var replacements = 0
        replica.onChange = { _ in replacements += 1 }
        try replica.apply(gap)
        try replica.apply(gap)
        XCTAssertFalse(replica.isReady)
        let deadline = ContinuousClock.now + .seconds(3)
        while !replica.isReady && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(replica.isReady)
        XCTAssertEqual(replacements, 1)
        XCTAssertEqual(replica.state.windows.map(\.id), [1])
        var failed = 0
        replica.enqueue(.closeWindow(1)) { if case .failure = $0 { failed += 1 } }
        replica.enqueue(.createWindow()) { if case .failure = $0 { failed += 1 } }
        client.disconnect()
        XCTAssertEqual(failed, 2)
        XCTAssertFalse(replica.isReady)
        replica.enqueue(.createWindow()) { if case .failure = $0 { failed += 1 } }
        XCTAssertEqual(failed, 3)
        var next: Welcome?
        for _ in 0..<50 {
            do { next = try launcher.connect(); break }
            catch Handshake.Failure.busy { try await Task.sleep(for: .milliseconds(10)) }
        }
        let second = try XCTUnwrap(next)
        XCTAssertNotEqual(second.attachment, welcome.attachment)
        try await client.attach(welcome: second, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
        let status = try launcher.status()
        XCTAssertEqual(replica.revision, status.revision)
        XCTAssertEqual(replica.state.windows.count, status.windows)
        XCTAssertLessThanOrEqual(replica.revision, 3)
        try await replica.send(.createWindow())
        XCTAssertEqual(replica.revision, status.revision + 1)
        XCTAssertEqual(replica.state.windows.count, status.windows + 1)
        XCTAssertEqual(replica.state.activeWindowID, 2)
    }

    func testStaleIntentDoesNotRetryOrCarryQueuedEditsAcrossResync() async throws {
        let (root, launcher) = try fixture()
        let welcome = try await launcher.connectOrStart(.CLI)
        let client = DaemonClient()
        let replica = WorkspaceReplica()
        defer { client.disconnect() }
        try await client.attach(welcome: welcome, connection: XCTUnwrap(launcher.takeConnection()), replica: replica)
        try await replica.send(.createWindow())
        try createWindowWithCLI(root)
        var failures: [WorkspaceError] = []
        for command in [WorkspaceCommand.closeWindow(1), .createWindow()] {
            replica.enqueue(command) { result in
                if case .failure(let reason as WorkspaceError) = result { failures.append(reason) }
            }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while (failures.count < 2 || !replica.isReady) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(failures, [.staleRevision(current: 3), .staleRevision(current: 3)])
        XCTAssertEqual(replica.state.windows.map(\.id), [1, 2])
        try await replica.send(.focusWindow(1))
        XCTAssertEqual(replica.revision, 4)
    }

    private func socketPair() throws -> (FileHandle, FileHandle) {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        return (FileHandle(fileDescriptor: pair[0], closeOnDealloc: true),
                FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
    }

    func testPeerDisconnectAfterReceivingCloseFailsPendingAndQueuedCommands() async throws {
        let (socket, peer) = try socketPair()
        let server = try AttachmentChannel<DaemonControl, GUIControl>(socket: peer)
        defer { server.disconnect() }
        let model = WorkspaceModel()
        let initial = try model.generated(.createWindow())
        XCTAssertTrue(server.enqueue(.control(.snapshot(initial))))
        let welcome = try Handshake().negotiate(Hello(role: .gui))
        let client = DaemonClient()
        let replica = WorkspaceReplica()
        defer { client.disconnect() }
        try await client.attach(welcome: welcome, connection: socket, replica: replica)
        var failures = 0
        var disconnects = 0
        replica.onDisconnect = { disconnects += 1 }
        replica.enqueue(.closeWindow(1)) { if case .failure = $0 { failures += 1 } }
        replica.enqueue(.createWindow()) { if case .failure = $0 { failures += 1 } }
        guard case .control(.command(let request)) = try server.read(deadline: .now() + 2) else {
            return XCTFail("Expected close command")
        }
        XCTAssertEqual(request.command, .closeWindow(1))
        server.disconnect()
        let deadline = ContinuousClock.now + .seconds(2)
        while replica.isReady && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(replica.isReady)
        XCTAssertEqual(disconnects, 1)
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(replica.state.windows.map(\.id), [1])
    }

    func testBoundedBinaryEnvelopeReservesRoomForControlWhenWriterStalls() throws {
        let (socket, peer) = try socketPair()
        defer { try? peer.close() }
        let channel = try AttachmentChannel<GUIControl, DaemonControl>(socket: socket)
        defer { channel.disconnect() }
        let cursor = PaneCursor(epoch: UUID(), pane: PaneIdentity(id: 1), generation: UUID(), sequence: 0)
        let pane = PaneFrame(cursor: cursor, kind: .input(attachment: UUID()),
                             bytes: Data(repeating: 0xfe, count: PaneFrame.maxChunk))
        let payload = try AttachmentFrame<GUIControl>.pane(pane).payload()
        XCTAssertEqual(try PaneFrame(payload: Data(payload.dropFirst())), pane)
        guard case .pane(let decoded) = try AttachmentFrame<GUIControl>(payload: payload) else {
            return XCTFail("Expected binary pane")
        }
        XCTAssertEqual(decoded, pane)
        XCTAssertThrowsError(try AttachmentFrame<GUIControl>(payload: Data([2])))
        XCTAssertThrowsError(try AttachmentFrame<GUIControl>(payload: Data(count: GUIControl.maxSize + 1)))
        var accepted = 0
        for _ in 0..<16 {
            guard channel.enqueue(.pane(pane)) else { break }
            accepted += 1
        }
        XCTAssertGreaterThan(accepted, 0)
        XCTAssertLessThanOrEqual(accepted, 4)
        XCTAssertTrue(channel.enqueue(.control(.resync)))
        channel.disconnect()
        XCTAssertFalse(channel.enqueue(.control(.resync)))
    }
}
