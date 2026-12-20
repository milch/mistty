import Darwin
import MisttyShared
import XCTest

final class PaneStreamTests: XCTestCase {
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
        let policyRevision: UInt64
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
        let socket: FileHandle
        let attachment: UUID
        let cursor: PaneCursor

        static func read(_ fd: Int32) throws -> PaneFrame {
            guard let payload = UnixSocket.receiveFrame(fd: fd, maxSize: PaneFrame.maxSize, deadline: .now() + 3)
            else { throw DaemonFixture.Failure.missingFrame }
            return try PaneFrame(payload: payload)
        }

        func send(_ kind: PaneFrame.Kind, as target: PaneCursor? = nil, bytes: String = "") throws {
            let frame = PaneFrame(cursor: target ?? cursor, kind: kind, bytes: Data(bytes.utf8))
            XCTAssertTrue(UnixSocket.sendFrame(fd: socket.fileDescriptor, payload: try frame.payload()))
        }

        func next() throws -> PaneFrame { try Self.read(socket.fileDescriptor) }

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

    private func connect(_ root: String) throws -> Client {
        let deadline = DispatchTime.now() + 4
        while DispatchTime.now() < deadline {
            let fd = UnixSocket.connect(path: DaemonPaths(fixtureRoot: root).gui)
            defer { usleep(5000) }
            guard fd >= 0 else { continue }
            let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let hello = try JSONEncoder().encode(Hello(role: .gui))
            guard UnixSocket.sendFrame(fd: fd, payload: hello),
                  let payload = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: deadline)
            else { throw DaemonFixture.Failure.missingFrame }
            let reply = try JSONDecoder().decode(Handshake.Reply.self, from: payload)
            if reply.error == .busy { continue }
            let welcome = try XCTUnwrap(reply.welcome)
            let frame = try Client.read(fd)
            XCTAssertEqual(frame.kind, .published)
            XCTAssertEqual(frame.cursor.epoch, welcome.epoch)
            return Client(socket: socket, attachment: try XCTUnwrap(welcome.attachment), cursor: frame.cursor)
        }
        throw DaemonFixture.Failure.timeout
    }

    private func launch(_ argv: [String]) throws -> String {
        let root = "/private/tmp/mistty-\(UUID())"
        let process = Process()
        process.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("misttyd")
        process.arguments = ["--proof-root", root, "--"] + argv
        try process.run()
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: root)
        }
        return root
    }

    func testStoppedReaderDoesNotBlockPTY() throws {
        let root = try launch(["/bin/sh", "-c", "read line; dd if=/dev/zero bs=65536 count=128 2>/dev/null && touch done; exec /bin/cat"])
        let client = try connect(root)
        try client.acknowledge()
        try client.send(.input(attachment: client.attachment), bytes: "start\n")
        let deadline = DispatchTime.now() + 8
        while !FileManager.default.fileExists(atPath: root + "/done") {
            guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
            usleep(5000)
        }
        var next = try client.next()
        while next.kind == .output { next = try client.next() }
        XCTAssertEqual(next.kind, .resync(.overflow))
        let replacement = try connect(root)
        XCTAssertEqual(client.cursor.pane, replacement.cursor.pane)
        try replacement.acknowledge()
    }

    func testRejectsUnreadyAndStaleInputAndResize() throws {
        let root = try launch(["/bin/cat"])
        let first = try connect(root)
        try first.socket.close()
        let client = try connect(root)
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
