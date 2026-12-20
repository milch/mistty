import MisttyShared
import XCTest
@testable import Mistty

@MainActor
final class RemoteSurfaceTests: HeadlessCLIFixture {
    private final class View: RemoteSurfaceSink {
        var expected: Data? = Data([1, 2])
        var mounted = false
        var rejectedPasteLimit: Int?
        func pasteTooLarge(limit: Int) { rejectedPasteLimit = limit }
        var inputEnabledWhileRestoring = false
        var appliedSequences = [UInt64]()
        var sizes = [GridSize]()
        var write: (@MainActor (Data) -> Void)?
        var geometry: (@MainActor (GridSize) -> Void)?

        func restore(_ snapshot: SnapshotCut, write: @escaping @MainActor (Data) -> Void,
                     geometry: @escaping @MainActor (GridSize) -> Void) -> Bool {
            inputEnabledWhileRestoring = mounted
            self.write = write
            self.geometry = geometry
            write(Data([7]))
            sizes.append(snapshot.size)
            return expected.map { $0 == snapshot.bytes } ?? !snapshot.bytes.isEmpty
        }

        func mount() { mounted = true }
        func discard() { mounted = false }
        func apply(_ frame: PaneFrame) -> Bool {
            if case .geometry(let size) = frame.kind { sizes.append(size) }
            appliedSequences.append(frame.cursor.sequence)
            return true
        }
    }

    @MainActor
    private final class Client {
        var frames = [PaneFrame]()
        var replayedInput: [Data] { frames.compactMap { if case .input = $0.kind { $0.bytes } else { nil } } }

        func send(_ frame: PaneFrame) -> Bool {
            frames.append(frame)
            return true
        }
    }

    private let view = View()
    private let client = Client()
    private lazy var remote = RemoteSurface(sink: view)
    private let size = GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
    private let larger = GridSize(columns: 90, rows: 30, pixelWidth: 900, pixelHeight: 600)
    private let epoch = UUID()
    private let pane = PaneIdentity(id: 1, instance: UUID())

    private func cut() -> PaneCursor {
        PaneCursor(epoch: epoch, pane: pane, generation: UUID(), sequence: 40)
    }

    private func start(_ cursor: PaneCursor, attachment: UUID = UUID()) throws {
        try remote.begin(cursor, attachment: attachment, send: client.send)
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotHeader(
            size: size, configRevision: 0, byteCount: 2)))
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotChunk(offset: 0), bytes: Data([1])))
    }

    private func finish(_ cursor: PaneCursor, token: UUID = UUID()) throws {
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotChunk(offset: 1), bytes: Data([2])))
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotEnd(token: token)))
    }

    func testBatchedOutputAdvancesSequenceAndCannotCrossGeometryOrGaps() throws {
        let cursor = cut()
        try start(cursor)
        try finish(cursor)
        try remote.confirmReady(cursor)
        var first = PaneFrame(cursor: cursor.at(41), kind: .output, bytes: Data([1]))
        XCTAssertFalse(first.appendOutput(Data([2]), sequence: 43))
        XCTAssertTrue(first.appendOutput(Data([2, 3]), sequence: 42))
        XCTAssertThrowsError(try first.payload(compact: false))
        let decoded = try PaneFrame(payload: first.payload())
        XCTAssertEqual(decoded.bytes, Data([1, 2, 3]))
        XCTAssertEqual(decoded.lastSequence, 42)
        try remote.accept(decoded)
        var geometry = PaneFrame(cursor: cursor.at(43), kind: .geometry(larger))
        XCTAssertFalse(geometry.appendOutput(Data([4]), sequence: 44))
        try remote.accept(geometry)
        XCTAssertEqual(view.appliedSequences, [41, 43])
        XCTAssertThrowsError(try remote.accept(first))
    }

    func testPolicyChangeRequiresFreshCutBeforeMoreOutput() throws {
        let first = cut()
        try start(first)
        try finish(first)
        try remote.confirmReady(first)
        XCTAssertThrowsError(try remote.accept(PaneFrame(cursor: first.at(41), kind: .policy(revision: 1))))
        XCTAssertFalse(view.mounted)
        let next = cut().at(41)
        try start(next)
        try finish(next)
        try remote.confirmReady(next)
        XCTAssertTrue(view.mounted)
    }

    func testLossDuringSnapshot() throws {
        try start(cut())
        remote.disconnect()
        XCTAssertTrue(view.sizes.isEmpty)
        let current = cut()
        let id = UUID(), token = UUID()
        try start(current, attachment: id)
        try finish(current, token: token)
        view.write?(Data([3]))
        XCTAssertFalse(view.mounted)
        XCTAssertEqual(client.frames, [PaneFrame(cursor: current, kind: .ready(attachment: id, token: token))])
        try remote.confirmReady(current)
        XCTAssertTrue(view.mounted)
        view.geometry?(larger)
        XCTAssertEqual(client.frames.last, PaneFrame(cursor: current, kind: .resize(attachment: id, size: larger)))
        XCTAssertEqual(view.sizes, [size])
        try remote.accept(PaneFrame(cursor: current.at(41), kind: .geometry(larger)))
        try remote.accept(PaneFrame(cursor: current.at(42), kind: .output, bytes: Data([4])))
        XCTAssertEqual(view.sizes, [size, larger])
        XCTAssertFalse(view.inputEnabledWhileRestoring)
        XCTAssertEqual(view.appliedSequences, [41, 42])
        XCTAssertEqual(client.replayedInput.count, 0)
    }

    func testDisplayRenewsExactlyOneSubscriptionAfterInterruptedSnapshot() async throws {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        let socket = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        let server = try AttachmentChannel<DaemonControl, GUIControl>(socket: peer)
        let transport = DaemonClient()
        let replica = WorkspaceReplica()
        defer { transport.disconnect(); server.disconnect() }
        let welcome = try Handshake().negotiate(Hello(role: .gui))
        let initial = WorkspaceChange(revision: 1, commandID: nil, state: WorkspaceState())
        XCTAssertTrue(server.enqueue(.control(.snapshot(initial))))
        try await transport.attach(welcome: welcome, connection: socket, replica: replica)
        let store = WindowsStore(replica: replica)
        let display = PaneDisplay(pane: MisttyPane(remote: pane), store: store)
        let cancel = display.subscribe(client: transport, attachment: try XCTUnwrap(welcome.attachment))
        defer { cancel() }
        func next() async throws -> AttachmentFrame<GUIControl> {
            try await Task.detached { try server.read(deadline: .now() + 3) }.value
        }
        guard case .control(.subscribe(pane, let first)) = try await next() else {
            return XCTFail("Expected subscription")
        }
        let cut = PaneCursor(epoch: welcome.epoch, pane: pane, generation: first, sequence: 40)
        for kind in [PaneFrame.Kind.published, .snapshotHeader(size: size, configRevision: 0, byteCount: 2),
                     .resync(.overflow)] {
            XCTAssertTrue(server.enqueue(.pane(PaneFrame(cursor: cut, kind: kind))))
        }
        guard case .control(.unsubscribe(pane, first)) = try await next(),
              case .control(.subscribe(pane, let second)) = try await next() else {
            return XCTFail("Expected ordered replacement")
        }
        XCTAssertNotEqual(first, second)
        transport.reloadConfig()
        guard case .control(.reload) = try await next() else {
            return XCTFail("Duplicate subscription or replayed input")
        }
    }

    func testOldCallbacksAndGenerationsCannotSendToNewConnection() throws {
        let old = cut(), current = cut()
        try start(old)
        try finish(old)
        try remote.confirmReady(old)
        let stale = try XCTUnwrap(view.write)
        remote.disconnect()
        stale(Data([1]))
        XCTAssertThrowsError(try start(old))
        try start(current)
        try finish(current)
        try remote.confirmReady(current)
        stale(Data([2]))
        view.write?(Data([3]))
        XCTAssertEqual(client.replayedInput, [Data([3])])
        XCTAssertThrowsError(try remote.accept(PaneFrame(cursor: old.at(41), kind: .output, bytes: Data([4]))))
        XCTAssertFalse(view.mounted)
        XCTAssertTrue(view.appliedSequences.isEmpty)
    }

    func testPasteTooLargeReportsLimitWithoutSendingPartialInput() throws {
        let cursor = cut()
        try start(cursor)
        try finish(cursor)
        try remote.confirmReady(cursor)
        let before = client.frames.count
        XCTAssertFalse(remote.paste(Data(count: 256 * 1024 + 1), from: cursor))
        XCTAssertEqual(client.frames.count, before)
        XCTAssertEqual(view.rejectedPasteLimit, 256 * 1024)
        XCTAssertTrue(remote.paste(Data(count: 256 * 1024), from: cursor))
        XCTAssertEqual(client.frames.last?.bytes.count, 256 * 1024)
    }

    func testPasteIsBoundToLiveSurface() throws {
        let cursor = cut(), id = UUID(), text = Data("fixture".utf8)
        try start(cursor, attachment: id)
        try finish(cursor)
        XCTAssertFalse(remote.paste(text, from: cursor))
        try remote.confirmReady(cursor)
        XCTAssertFalse(remote.paste(text, from: cut()))
        XCTAssertTrue(remote.paste(text, from: cursor))
        let sent = try XCTUnwrap(client.frames.last)
        XCTAssertEqual(try PaneFrame(payload: sent.payload()),
                       PaneFrame(cursor: cursor, kind: .paste(attachment: id), bytes: text))
        remote.disconnect()
        XCTAssertFalse(remote.paste(text, from: cursor))
    }

    func testStaleAndPartialTransfersDoNotEnableInput() throws {
        let cursor = cut()
        try start(cursor)
        XCTAssertThrowsError(try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotEnd(token: UUID()))))
        try start(cut())
        XCTAssertThrowsError(try finish(cursor))
        let wrong = PaneCursor(epoch: epoch, pane: .init(id: 1, instance: UUID()), generation: UUID(), sequence: 40)
        XCTAssertThrowsError(try start(wrong))
        let restarted = PaneCursor(epoch: UUID(), pane: pane, generation: UUID(), sequence: 40)
        XCTAssertThrowsError(try start(restarted))
        let invalid = cut()
        try start(invalid)
        try remote.accept(PaneFrame(cursor: invalid, kind: .snapshotChunk(offset: 1), bytes: Data([9])))
        XCTAssertThrowsError(try remote.accept(PaneFrame(cursor: invalid, kind: .snapshotEnd(token: UUID()))))
        XCTAssertFalse(view.mounted)
        XCTAssertTrue(client.frames.isEmpty)
    }

    func testSequenceGapDiscardsSurface() throws {
        let cursor = cut()
        try start(cursor)
        try finish(cursor)
        try remote.confirmReady(cursor)
        XCTAssertThrowsError(try remote.accept(PaneFrame(cursor: cursor.at(42), kind: .geometry(larger))))
        XCTAssertFalse(view.mounted)
        XCTAssertTrue(view.appliedSequences.isEmpty)
    }

    func testTeardownHoldsSlotAcrossRetry() throws {
        let paths = try startPane()
        var retry = PaneDisplay.Retry()
        let (first, socket) = try connectGUI(paths)
        XCTAssertEqual(retry.next(after: .seconds(15)), .milliseconds(100))
        let newcomer = DaemonLauncher(fixtureRoot: paths.directory, helper: URL(filePath: "/dev/null"), role: .gui)
        XCTAssertThrowsError(try newcomer.connect()) { error in
            XCTAssertEqual(error as? Handshake.Failure, .busy)
            XCTAssertEqual(error.localizedDescription, "Another GUI is attached.")
        }
        XCTAssertEqual(retry.next(after: .milliseconds(1)), .milliseconds(200))
        XCTAssertEqual(retry.next(after: .seconds(15)), .milliseconds(100))
        try socket.close()
        let (reattached, replacement) = try connectGUI(paths)
        XCTAssertEqual(reattached.epoch, first.epoch)
        XCTAssertNotEqual(reattached.attachment, first.attachment)
        try replacement.close()
    }

    func testPrivateDaemonRoundTrip() async throws {
        let paths = try startPane()
        let transport = DaemonClient()
        let replica = WorkspaceReplica()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            transport.disconnect()
        }
        defer {
            timeout.cancel()
            transport.disconnect()
        }

        func subscribe() async throws -> (UUID, AsyncThrowingStream<PaneFrame, Error>) {
            let (welcome, socket) = try connectGUI(paths)
            try await transport.attach(welcome: welcome, connection: socket, replica: replica)
            let pane = try XCTUnwrap(replica.state.activePane?.identity)
            return (try XCTUnwrap(welcome.attachment), try await transport.subscribe(pane))
        }

        view.expected = nil
        let (first, initial) = try await subscribe()
        var interrupted: PaneCursor?
        for try await frame in initial {
            if frame.kind == .published {
                try remote.begin(frame.cursor, attachment: first, send: transport.send)
                continue
            }
            try remote.accept(frame)
            if case .snapshotChunk = frame.kind {
                interrupted = frame.cursor
                break
            }
        }
        let previous = try XCTUnwrap(interrupted)
        transport.disconnect()
        remote.disconnect()
        XCTAssertFalse(view.mounted)

        let (attachment, stream) = try await subscribe()
        XCTAssertNotEqual(attachment, first)
        var echoed = Data()
        var published: PaneCursor?
        for try await frame in stream {
            if frame.kind == .published {
                XCTAssertEqual(frame.cursor.pane, previous.pane)
                XCTAssertNotEqual(frame.cursor.generation, previous.generation)
                published = frame.cursor
                try remote.begin(frame.cursor, attachment: attachment, send: transport.send)
                continue
            }
            try remote.accept(frame)
            switch frame.kind {
            case .snapshotEnd:
                try await transport.flushReady()
                try remote.confirmReady(frame.cursor)
                view.geometry?(larger)
            case .geometry(let accepted):
                XCTAssertEqual(accepted, larger)
                view.write?(Data("test\n".utf8))
            case .output:
                echoed.append(frame.bytes)
            default: break
            }
            if echoed.contains(10) { break }
        }
        let cursor = try XCTUnwrap(published)
        XCTAssertEqual(view.sizes, [GridSize(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0), larger])
        XCTAssertTrue(echoed.starts(with: "test".utf8))
        let stale = try XCTUnwrap(view.write)
        let oversized = PaneFrame(cursor: cursor, kind: .input(attachment: attachment),
                                  bytes: Data(repeating: 0, count: 4 * 1024 * 1024))
        XCTAssertFalse(transport.send(oversized))
        XCTAssertFalse(transport.send(PaneFrame(cursor: cursor, kind: .input(attachment: attachment),
                                               bytes: Data([9]))))
        do {
            for try await _ in stream { break }
            XCTFail("Writer overflow must invalidate the subscription")
        } catch RemoteSurface.Failure.disconnected {}
        try await transport.flushReady()
        try await replica.send(.setSidebar(window: 1, visible: false))
        XCTAssertEqual(replica.state.activeWindow?.sidebarVisible, false)
        transport.disconnect()
        remote.disconnect()
        stale(Data([9]))
        XCTAssertFalse(view.mounted)
    }
}
