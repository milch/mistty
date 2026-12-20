import Darwin
@testable import Mistty
@testable import MisttyShared
import XCTest

final class DaemonHandshakeTests: XCTestCase {
    func testCompactFramesRequirePeerSupport() throws {
        let hello = Hello(role: .gui)
        let wire = try JSONEncoder().encode(hello)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        legacy.removeValue(forKey: "compactFrames")
        let old = try JSONDecoder().decode(Hello.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(try Handshake().negotiate(old).compactFrames)
        XCTAssertEqual(try Handshake().negotiate(hello).compactFrames, true)
    }

    func testCodecMatchesPrivateNativeBuild() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let stamp = root.appendingPathComponent("vendor/ghostty/zig-out/.mistty-build")
        let fields = try String(contentsOf: stamp, encoding: .utf8).split(separator: "\n")
        guard fields.count == 4 else { return XCTFail("Incomplete Ghostty build stamp") }
        XCTAssertEqual(fields[0].prefix(9), "83fb95624")
        XCTAssertEqual(fields[2], "-Dapp-runtime=none -Doptimize=ReleaseFast -Dxcframework-target=native -Demit-macos-app=false")
        XCTAssertEqual(fields[3], "-Demit-lib-vt=true -Demit-xcframework=true -Doptimize=ReleaseFast")
        XCTAssertEqual(Handshake.codec, "ghostty-83fb95624-patches-\(fields[1].prefix(16))-native-ReleaseFast-app-runtime-none-lib-vt-v1")
    }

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
        try slow.write(contentsOf: Data([0, 0, 0, 32, 123]))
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
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        XCTAssertEqual(setsockopt(slow.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                  socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
        var byte: UInt8 = 0
        XCTAssertEqual(recv(slow.fileDescriptor, &byte, 1, 0), 0)
        XCTAssertEqual(try exchange(connect(root), role: "probe").welcome?.epoch, first.epoch)
    }

    private func legacyListener(at path: String, listening: Bool = true) throws -> FileHandle {
        var addr = try XCTUnwrap(UnixSocket.makeSockaddr(path: path))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let listener = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, !listening || listen(fd, 5) == 0 else { throw POSIXError(.EIO) }
        return listener
    }

    func testSaturatedLegacyListenerSurvives() throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        do {
            let previous = try SocketOwner.acquire(paths: paths).listen(gui: false)
            XCTAssertGreaterThanOrEqual(previous.fileDescriptor, 0)
        }
        XCTAssertEqual(unlink(paths.cli), 0)
        let listener = try legacyListener(at: paths.cli)
        try assertSaturatedListenerSurvives(listener, paths: paths)
    }

    func testLegacyListenerStartsDuringRegistration() throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        var legacy: FileHandle?
        do {
            let owner = try SocketOwner.acquire(paths: paths)
            XCTAssertThrowsError(try owner.listen(gui: false) {
                _ = unlink(paths.cli)
                legacy = try self.legacyListener(at: paths.cli)
            })
        }
        try assertSaturatedListenerSurvives(XCTUnwrap(legacy), paths: paths)
    }

    private func assertSaturatedListenerSurvives(_ listener: FileHandle, paths: DaemonPaths) throws {
        var clients: [Int32] = []
        defer {
            for client in clients { close(client) }
            try? listener.close()
        }
        for _ in 0..<64 {
            let fd = UnixSocket.connect(path: paths.cli, nonBlocking: true)
            if fd < 0 {
                let reason = errno
                XCTAssertEqual(reason, ECONNREFUSED)
                break
            }
            clients.append(fd)
        }
        XCTAssertFalse(clients.isEmpty)
        XCTAssertLessThan(clients.count, 64)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
        XCTAssertEqual(fcntl(listener.fileDescriptor, F_SETFL, O_NONBLOCK), 0)
        for _ in clients {
            let fd = accept(listener.fileDescriptor, nil, nil)
            XCTAssertGreaterThanOrEqual(fd, 0)
            close(fd)
        }
        let peer = UnixSocket.connect(path: paths.cli)
        XCTAssertGreaterThanOrEqual(peer, 0)
        close(peer)
    }

    func testLegacyListenerAndStaleSocket() throws {
        for gui in [false, true] {
            let root = try fixture()
            let paths = DaemonPaths(fixtureRoot: root)
            let endpoint = gui ? paths.gui : paths.cli
            let listener = try legacyListener(at: endpoint)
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
            if gui {
                XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
                XCTAssertTrue(FileManager.default.fileExists(atPath: endpoint))
            } else {
                let daemon = try launch(root)
                try eventually { (try? self.connect(root)) != nil }
                XCTAssertTrue(daemon.isRunning)
                XCTAssertNotNil(try exchange(connect(root), role: "probe").welcome)
            }
        }
    }

    @MainActor
    func testDisabledDirectOwnerMigratesLegacySocket() async throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        let legacy = try legacyListener(at: paths.cli)
        try legacy.close()
        let owner = try XCTUnwrap(MisttyMain.acquireDirectOwner(enabled: false, paths: paths))
        let listener = try owner.listen(gui: false)
        withExtendedLifetime(listener) {
            let peer = UnixSocket.connect(path: paths.cli)
            XCTAssertGreaterThanOrEqual(peer, 0)
            close(peer)
        }
    }

    func testLegacyCLIRequiresAbsenceAndStablePrivateIdentity() throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        let bound = try legacyListener(at: paths.cli, listening: false)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
        XCTAssertEqual(listen(bound.fileDescriptor, 1), 0)
        let peer = UnixSocket.connect(path: paths.cli)
        XCTAssertGreaterThanOrEqual(peer, 0)
        close(peer)
        try bound.close()
        XCTAssertEqual(chmod(paths.cli, 0o644), 0)
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
        XCTAssertEqual(chmod(paths.cli, 0o600), 0)
        let (owner, clear) = try SocketOwner.reserve(paths: paths)
        XCTAssertEqual(unlink(paths.cli), 0)
        let replacement = try legacyListener(at: paths.cli)
        try withExtendedLifetime(owner) {
            XCTAssertThrowsError(try clear())
            try assertSaturatedListenerSurvives(replacement, paths: paths)
        }
    }

    func testManagedListenersHoldLockAndCanBeReclaimed() throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        do {
            let owner = try SocketOwner.acquire(paths: paths)
            let sockets = try [owner.listen(gui: false), owner.listen(gui: true)]
            try withExtendedLifetime(sockets) {
                XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
            }
        }
        let listener = try SocketOwner.acquire(paths: paths).listen(gui: true)
        try withExtendedLifetime(listener) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cli))
            XCTAssertTrue(FileManager.default.fileExists(atPath: paths.gui))
            XCTAssertThrowsError(try SocketOwner.acquire(paths: paths)) {
                XCTAssertEqual(($0 as? POSIXError)?.code.rawValue, EWOULDBLOCK)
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
        let current = try XCTUnwrap(handshake.negotiate(Hello(role: .gui, build: "2.0.0")).attachment)
        handshake.revoke(old)
        XCTAssertThrowsError(try handshake.negotiate(hello))
        XCTAssertEqual(handshake.attachedBuild, "2.0.0")
        handshake.revoke(current)
        XCTAssertNil(handshake.attachedBuild)
        XCTAssertNoThrow(try handshake.negotiate(hello))
    }
}
