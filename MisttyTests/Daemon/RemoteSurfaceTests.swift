import MisttyShared
import XCTest
@testable import Mistty

@MainActor
final class RemoteSurfaceTests: XCTestCase {
    private final class View: RemoteSurfaceSink {
        var expected: Data? = Data([1, 2])
        var mounted = false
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
        var subscriptions = 0
        var resubscriptions: Int { max(subscriptions - 1, 0) }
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
        client.subscriptions += 1
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotHeader(
            size: size, configRevision: 0, byteCount: 2)))
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotChunk(offset: 0), bytes: Data([1])))
    }

    private func finish(_ cursor: PaneCursor, token: UUID = UUID()) throws {
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotChunk(offset: 1), bytes: Data([2])))
        try remote.accept(PaneFrame(cursor: cursor, kind: .snapshotEnd(token: token)))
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
        XCTAssertEqual(client.resubscriptions, 1)
        XCTAssertEqual(client.replayedInput.count, 0)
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
        let daemon = Handshake()
        let hello = Hello(role: .gui)
        var retry = ProofReconnect()
        let first = try daemon.negotiate(hello)
        retry.didAttach()
        let lost = retry.after(RemoteSurface.Failure.disconnected, elapsed: .seconds(15))
        XCTAssertEqual(lost.delay, .milliseconds(100))

        XCTAssertThrowsError(try daemon.negotiate(hello)) { error in
            XCTAssertEqual(error as? Handshake.Failure, .busy)
            var newcomer = ProofReconnect()
            let initial = newcomer.after(error, elapsed: .zero)
            XCTAssertNil(initial.delay)
            XCTAssertEqual(initial.message, "Another GUI is attached")
            let pending = retry.after(error, elapsed: .milliseconds(1))
            XCTAssertEqual(pending.delay, .milliseconds(200))
        }
        daemon.revoke(try XCTUnwrap(first.attachment))
        let reattached = try daemon.negotiate(hello)
        XCTAssertEqual(reattached.epoch, first.epoch)
        XCTAssertNotEqual(reattached.attachment, first.attachment)
    }

    func testPrivateDaemonRoundTrip() async throws {
        let root = "/private/tmp/mistty-\(UUID())"
        let paths = DaemonPaths(fixtureRoot: root)
        let server = Process()
        server.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("misttyd")
        server.arguments = ["--proof-root", root, "--", "/bin/cat"]
        try server.run()
        let transport = DaemonClient()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            transport.disconnect()
        }
        defer {
            timeout.cancel()
            transport.disconnect()
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
            try? FileManager.default.removeItem(atPath: root)
        }
        let deadline = ContinuousClock.now + .seconds(4)
        func connect() async throws -> Welcome {
            while true {
                do { return try await transport.attach(paths: paths) }
                catch {
                    guard ContinuousClock.now < deadline else { throw error }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        view.expected = nil
        let first = try await connect()
        let previous = try XCTUnwrap(transport.cursor)
        let initial = try await transport.subscribe(previous.pane)
        try remote.begin(previous, attachment: XCTUnwrap(first.attachment), send: transport.send)
        for try await frame in initial {
            try remote.accept(frame)
            if case .snapshotChunk = frame.kind { break }
        }
        transport.disconnect()
        remote.disconnect()
        XCTAssertFalse(view.mounted)

        let welcome = try await connect()
        let cursor = try XCTUnwrap(transport.cursor)
        XCTAssertEqual(cursor.pane, previous.pane)
        XCTAssertNotEqual(cursor.generation, previous.generation)
        let stream = try await transport.subscribe(cursor.pane)
        try remote.begin(cursor, attachment: XCTUnwrap(welcome.attachment), send: transport.send)
        var echoed = Data()
        for try await frame in stream {
            try remote.accept(frame)
            switch frame.kind {
            case .snapshotEnd:
                try await transport.flushReady()
                try remote.confirmReady(cursor)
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
        XCTAssertEqual(view.sizes, [size, larger])
        XCTAssertTrue(echoed.starts(with: "test".utf8))
        let stale = try XCTUnwrap(view.write)
        let oversized = PaneFrame(cursor: cursor, kind: .input(attachment: try XCTUnwrap(welcome.attachment)),
                                  bytes: Data(repeating: 0, count: 4 * 1024 * 1024))
        XCTAssertFalse(transport.send(oversized))
        do {
            try await transport.flushReady()
            XCTFail("Writer overflow should disconnect")
        } catch RemoteSurface.Failure.disconnected {}
        transport.disconnect()
        remote.disconnect()
        stale(Data([9]))
        XCTAssertFalse(view.mounted)
    }
}
