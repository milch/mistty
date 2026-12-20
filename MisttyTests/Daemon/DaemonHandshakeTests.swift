import Darwin
import MisttyShared
import XCTest

final class DaemonHandshakeTests: XCTestCase {
    private func fixture() throws -> String {
        let root = "/private/tmp/mistty-\(UUID())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(atPath: root) }
        return root
    }

    private func launch(_ root: String) throws -> Process {
        let process = try DaemonFixture.server(root: root)
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        return process
    }

    private func eventually(_ ready: () throws -> Bool) throws {
        let end = DispatchTime.now() + 5
        while try !ready() {
            guard DispatchTime.now() < end else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
    }

    private func connect(_ root: String) throws -> FileHandle {
        let fd = UnixSocket.connect(path: root + "/mistty-gui.sock")
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func exchange(_ handle: FileHandle, role: String = "gui",
                          codec: String = Handshake.codec, minimum: Int = 1) throws -> Handshake.Reply {
        let payload = try JSONSerialization.data(withJSONObject: [
            "role": role, "minimum": minimum, "maximum": 3, "codec": codec,
        ])
        let fd = handle.fileDescriptor
        XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: payload))
        let response = try XCTUnwrap(UnixSocket.receiveFrame(fd: fd, maxSize: 4096))
        return try JSONDecoder().decode(Handshake.Reply.self, from: response)
    }

    func testRaceAndIncompatiblePeers() throws {
        let root = try fixture()
        let contenders = try [launch(root), launch(root)]
        try eventually { contenders.contains { !$0.isRunning } && (try? self.connect(root)) != nil }
        let winners = contenders.filter(\.isRunning)
        XCTAssertEqual(winners.count, 1)
        let slow = try connect(root)
        defer { try? slow.close() }
        for data in [Data([0,0,0,0]), Data([255,255,255,255]), Data([0,0,0,4,0]), Data([0,0,0,1,123])] {
            let bad = try connect(root)
            try bad.write(contentsOf: data)
            shutdown(bad.fileDescriptor, SHUT_WR)
            XCTAssertNil(try bad.read(upToCount: 1))
        }
        XCTAssertEqual(try exchange(connect(root), minimum: 2).error, .incompatible)
        let probe = try XCTUnwrap(exchange(connect(root), role: "probe").welcome)
        XCTAssertNil(probe.attachment)
        let gui = try connect(root)
        let first = try XCTUnwrap(exchange(gui).welcome)
        XCTAssertEqual(probe.epoch, first.epoch)
        XCTAssertNotNil(first.attachment)
        XCTAssertEqual(first.version, 1)
        let secondGUI = try exchange(connect(root))
        XCTAssertEqual(secondGUI.error, .busy)
        let wrongCodec = try exchange(connect(root), codec: "unknown")
        XCTAssertEqual(wrongCodec.error, .incompatible)
        try gui.close()
        var next: Welcome?
        try eventually {
            next = try self.exchange(self.connect(root)).welcome
            return next != nil
        }
        let reconnected = try XCTUnwrap(next)
        XCTAssertEqual(reconnected.epoch, first.epoch)
        XCTAssertNotEqual(reconnected.attachment, first.attachment)
    }

    func testLegacyListenerAndStaleSocket() throws {
        for gui in [false, true] {
            let root = try fixture()
            let paths = DaemonPaths(fixtureRoot: root)
            let endpoint = gui ? paths.gui : paths.cli
            let listener = try SocketOwner.acquire(paths: paths).listen(gui: gui)
            var info = stat()
            XCTAssertEqual(lstat(endpoint, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o600)
            let contender = try launch(root)
            try eventually { !contender.isRunning }
            XCTAssertEqual(contender.terminationStatus, EX_UNAVAILABLE)
            let fd = UnixSocket.connect(path: endpoint)
            XCTAssertGreaterThanOrEqual(fd, 0)
            close(fd)
            try listener.close()
            let owner = try SocketOwner.acquire(paths: paths)
            XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint))
            try withExtendedLifetime(owner) {
                XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
            }
        }
    }

    func testUnsafePaths() throws {
        let root = try fixture()
        let paths = DaemonPaths(fixtureRoot: root)
        XCTAssertEqual(chmod(root, 0o755), 0)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
        XCTAssertEqual(chmod(root, 0o700), 0)
        let data = Data([42])
        try data.write(to: URL(fileURLWithPath: paths.cli))
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.cli)), data)
        let dev = DaemonPaths(fixtureRoot: root, dev: true)
        XCTAssertNotEqual(paths.recovery, dev.recovery)
        XCTAssertNotEqual(paths.lock, dev.lock)
        XCTAssertEqual(symlink(paths.cli, dev.gui), 0)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: dev))
        XCTAssertEqual(unlink(dev.gui), 0)
        XCTAssertEqual(unlink(dev.lock), 0)
        XCTAssertEqual(symlink(paths.lock, dev.lock), 0)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: dev))
    }

    func testLateDisconnectCannotRevokeCurrentAttachment() throws {
        let handshake = Handshake()
        let hello = Hello(role: .gui)
        let old = try XCTUnwrap(handshake.negotiate(hello).attachment)
        handshake.revoke(old)
        let current = try XCTUnwrap(handshake.negotiate(hello).attachment)
        handshake.revoke(old)
        XCTAssertThrowsError(try handshake.negotiate(hello))
        handshake.revoke(current)
        XCTAssertNoThrow(try handshake.negotiate(hello))
    }
}
