import Darwin
import MisttyShared
import XCTest

final class PaneStreamTests: HeadlessCLIFixture {
    struct Report: Decodable {
        struct Event: Decodable { let sequence: UInt64 }
        struct Terminal: Decodable { let grid: String }
        struct Subscriber: Decodable { let requiresResync: Bool }
        struct Other: Decodable { let bytesRead: Int }
        let events: [Event]
        let s: UInt64
        let replica, reference: Terminal
        let slow: Subscriber
        let otherPane: Other
        let corruptRejected, truncatedRejected, oversizedRejected, connectionOverflow: Bool
        let immediate, paced, ordered, threshold: Bool
        let policyRevision: UInt64
    }

    func testCompactStreamPacesBulkOutputAndFlushesBeforeResize() throws {
        let report = try DaemonFixture.streamProbe()
        XCTAssertTrue(report.immediate)
        XCTAssertTrue(report.paced)
        XCTAssertTrue(report.ordered)
        XCTAssertTrue(report.threshold)
    }

    func testCutDuringResizeAndOverflow() throws {
        let report = try DaemonFixture.streamProbe()
        let events = report.events, s = report.s
        let replica = report.replica, reference = report.reference
        let slow = report.slow, otherPane = report.otherPane
        XCTAssertEqual(events.map(\.sequence), [s+1, s+2])
        XCTAssertEqual(replica.grid, reference.grid)
        XCTAssertTrue(replica.grid.contains("🌊"))
        XCTAssertTrue(slow.requiresResync)
        XCTAssertGreaterThan(otherPane.bytesRead, 0)
        XCTAssertTrue(report.corruptRejected)
        XCTAssertTrue(report.truncatedRejected)
        XCTAssertTrue(report.oversizedRejected)
        XCTAssertTrue(report.connectionOverflow)
        XCTAssertEqual(report.policyRevision, 42)
    }
}

extension PaneStreamTests {
    private struct Client {
        typealias Channel = AttachmentChannel<GUIControl, DaemonControl>
        let channel: Channel
        let attachment: UUID
        let cursor: PaneCursor

        static func read(_ channel: Channel) throws -> PaneFrame {
            let deadline = DispatchTime.now() + 3
            while true {
                switch try channel.read(deadline: deadline) {
                case .pane(let frame): return frame
                case .control(.change): continue
                default: throw DaemonFixture.Failure.missingFrame
                }
            }
        }

        func send(_ kind: PaneFrame.Kind, as target: PaneCursor? = nil, bytes: String = "") throws {
            let frame = PaneFrame(cursor: target ?? cursor, kind: kind, bytes: Data(bytes.utf8))
            XCTAssertTrue(channel.enqueue(.pane(frame)))
        }

        func next() throws -> PaneFrame { try Self.read(channel) }

        func acknowledge() throws {
            guard case .snapshotHeader(_, _, let expected) = try next().kind else {
                throw DaemonFixture.Failure.missingFrame
            }
            var received = 0
            while received < expected {
                let chunk = try next()
                XCTAssertEqual(chunk.kind, .snapshotChunk(offset: received))
                XCTAssertEqual(chunk.cursor, cursor)
                received += chunk.bytes.count
            }
            XCTAssertEqual(received, expected)
            guard case .snapshotEnd(let token) = try next().kind else { throw DaemonFixture.Failure.missingFrame }
            try send(.ready(attachment: attachment, token: token))
        }
    }

    private func connect(_ paths: DaemonPaths) throws -> Client {
        let (welcome, socket) = try connectGUI(paths)
        let channel = try Client.Channel(socket: socket)
        guard case .control(.snapshot(let initial)) = try channel.read(deadline: .now() + 3) else {
            throw DaemonFixture.Failure.missingFrame
        }
        let pane = try XCTUnwrap(initial.state.activePane?.identity)
        let generation = UUID()
        XCTAssertTrue(channel.enqueue(.control(.subscribe(pane, generation: generation))))
        let frame = try Client.read(channel)
        XCTAssertEqual(frame.kind, .published)
        XCTAssertEqual(frame.cursor.epoch, welcome.epoch)
        XCTAssertEqual(frame.cursor.pane, pane)
        XCTAssertEqual(frame.cursor.generation, generation)
        return Client(channel: channel, attachment: try XCTUnwrap(welcome.attachment), cursor: frame.cursor)
    }

    func testSustainedOutputDeliversFinalPartialFrameWithoutMoreEvents() throws {
        let paths = try startPane("sh -c 'read line; dd if=/dev/zero bs=1024 count=131 2>/dev/null; exec /bin/cat'")
        let client = try connect(paths)
        defer { client.channel.disconnect() }
        try client.acknowledge()
        try client.send(.input(attachment: client.attachment), bytes: "start\n")
        var sequence = client.cursor.sequence
        var bytes = Data()
        while bytes.count < 131 * 1024 {
            let frame = try client.next()
            XCTAssertEqual(frame.kind, .output)
            XCTAssertEqual(frame.cursor, client.cursor.at(sequence + 1))
            sequence = frame.lastSequence
            if let first = frame.bytes.firstIndex(of: 0) {
                bytes.append(frame.bytes[first...])
            }
        }
        XCTAssertEqual(bytes, Data(repeating: 0, count: 131 * 1024))
    }

    func testStoppedReaderDoesNotBlockPTY() throws {
        let paths = try startPane("sh -c 'read line; dd if=/dev/zero bs=65536 count=256 2>/dev/null && touch done; exec /bin/cat'")
        let client = try connect(paths)
        try client.acknowledge()
        try client.send(.input(attachment: client.attachment), bytes: "start\n")
        let deadline = DispatchTime.now() + 8
        while !FileManager.default.fileExists(atPath: paths.directory + "/done") {
            guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
            usleep(5000)
        }
        var next = try client.next()
        while next.kind == .output { next = try client.next() }
        XCTAssertEqual(next.kind, .resync(.overflow))
        client.channel.disconnect()
        let replacement = try connect(paths)
        defer { replacement.channel.disconnect() }
        XCTAssertEqual(client.cursor.pane, replacement.cursor.pane)
        try replacement.acknowledge()
    }

    func testRejectsUnreadyAndStaleInputAndResize() throws {
        let paths = try startPane()
        let first = try connect(paths)
        first.channel.disconnect()
        let client = try connect(paths)
        defer { client.channel.disconnect() }
        let cursor = client.cursor
        XCTAssertEqual(first.cursor.pane, cursor.pane)
        XCTAssertNotEqual(first.cursor.generation, cursor.generation)
        let grid = GridSize(columns: 95, rows: 40, pixelWidth: 950, pixelHeight: 800)
        func reject(_ target: PaneCursor, _ attachment: UUID) throws {
            try client.send(.input(attachment: attachment), as: target, bytes: "stale\n")
            try client.send(.resize(attachment: attachment, size: grid), as: target)
        }
        try reject(cursor, client.attachment)
        try client.acknowledge()
        try reject(cursor, first.attachment)
        try reject(first.cursor, client.attachment)
        try reject(PaneCursor(epoch: UUID(), pane: cursor.pane, generation: cursor.generation,
                              sequence: cursor.sequence), client.attachment)
        try reject(PaneCursor(epoch: cursor.epoch, pane: PaneIdentity(id: cursor.pane.id, instance: UUID()),
                              generation: cursor.generation, sequence: cursor.sequence), client.attachment)
        try client.send(.resize(attachment: client.attachment, size: grid))
        let accepted = try client.next()
        XCTAssertEqual(accepted.kind, .geometry(grid))
        XCTAssertEqual(accepted.cursor, cursor.at(cursor.sequence + 1))
        try client.send(.input(attachment: client.attachment), bytes: "fresh\n")
        var output = Data()
        while !output.contains(10) {
            let next = try client.next()
            XCTAssertEqual(next.kind, .output)
            output.append(next.bytes)
        }
        XCTAssertTrue(output.starts(with: "fresh".utf8))
    }

    func testCompactDataFramesPreserveBinaryBytesAndRejectMalformedLengths() throws {
        let cursor = PaneCursor(epoch: UUID(), pane: PaneIdentity(id: 19), generation: UUID(), sequence: .max)
        let kinds: [PaneFrame.Kind] = [.output, .input(attachment: UUID()), .paste(attachment: UUID()),
                                       .snapshotChunk(offset: 900)]
        for kind in kinds {
            let frame = PaneFrame(cursor: cursor, kind: kind, bytes: Data([0, 0xff, 0xc3, 0]))
            let encoded = try frame.payload()
            let legacy = try frame.payload(compact: false)
            XCTAssertEqual(legacy.first, 0)
            XCTAssertEqual(try PaneFrame(payload: legacy), frame)
            XCTAssertLessThanOrEqual(encoded.count - frame.bytes.count, 88)
            XCTAssertEqual(try PaneFrame(payload: encoded), frame)
            XCTAssertThrowsError(try PaneFrame(payload: encoded + [0]))
            for size in 0..<encoded.count {
                XCTAssertThrowsError(try PaneFrame(payload: encoded.prefix(size)))
            }
        }
    }

    func testEnvelopeBounds() throws {
        let cursor = PaneCursor(epoch: UUID(), pane: PaneIdentity(id: 1, instance: UUID()),
                                generation: UUID(), sequence: 99)
        let frame = PaneFrame(cursor: cursor, kind: .output, bytes: Data(repeating: 255, count: PaneFrame.maxChunk))
        let payload = try frame.payload()
        XCTAssertEqual(try PaneFrame(payload: payload), frame)
        XCTAssertThrowsError(try PaneFrame(payload: payload.dropLast()))
        XCTAssertThrowsError(try PaneFrame(payload: Data(repeating: 255, count: 20)))
        XCTAssertThrowsError(try PaneFrame(cursor: cursor, kind: .output, bytes: frame.bytes + [0]).payload())
    }
}
