import Darwin
@testable import MisttyShared
import XCTest

final class DaemonUpgradeTests: XCTestCase {
    private func fixture() throws -> DaemonPaths {
        let root = "/private/tmp/mistty-\(UUID())"
        let paths = DaemonPaths(fixtureRoot: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(atPath: root) }
        return paths
    }

    private func start(_ paths: DaemonPaths) throws -> DaemonLauncher {
        let server = try DaemonFixture.server(root: paths.directory)
        addTeardownBlock {
            let pid = server.processIdentifier
            guard server.isRunning, kill(pid, 0) == 0 else { return }
            server.terminate()
            let deadline = DispatchTime.now() + 3
            while server.isRunning && kill(pid, 0) == 0 {
                guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
                usleep(10_000)
            }
        }
        let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: try XCTUnwrap(server.executableURL))
        let deadline = DispatchTime.now() + 5
        while !FileManager.default.fileExists(atPath: paths.cli) {
            guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
        return launcher
    }

    private func request(_ method: String, fd: Int32) throws {
        let data = try JSONSerialization.data(withJSONObject: ["v": 1, "method": method])
        XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: data))
        XCTAssertEqual(UnixSocket.receiveFrame(fd: fd, maxSize: 4096, deadline: .now() + 3)?.first, 0)
    }

    func testOldOwnerWithNewBundle() throws {
        let paths = try fixture()
        let launcher = try start(paths)
        let original = try launcher.status()
        let rejected = Hello(role: .gui, codec: "untested", build: "2.0.0")
        XCTAssertThrowsError(try launcher.negotiate(rejected)) { error in
            XCTAssertTrue(error.localizedDescription.contains("2.0.0"))
            XCTAssertTrue(error.localizedDescription.contains("daemon stop --yes"))
        }
        let incompatible = try launcher.status()
        XCTAssertEqual(incompatible.action, .keepOwner)
        let afterRejection = try launcher.status()
        XCTAssertEqual(afterRejection.pid, original.pid)
        let probe = try launcher.negotiate(Hello(role: .probe, build: "2.0.0"))
        XCTAssertEqual(probe?.status?.action, .keepOwner)
        let welcome = try XCTUnwrap(launcher.negotiate(Hello(role: .gui, build: "2.0.0"))?.welcome)
        XCTAssertEqual(welcome.epoch, original.epoch)
        let socket = try XCTUnwrap(launcher.takeConnection())
        let whileAttached = try launcher.status().action
        XCTAssertEqual(whileAttached, .keepOwner)
        let window = UnixSocket.connect(path: paths.cli)
        guard window >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(window) }
        try request("createWindow", fd: window)
        let pending = UnixSocket.connect(path: paths.cli)
        guard pending >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(pending) }
        try socket.close()
        let end = DispatchTime.now() + 3
        while try launcher.status().action == .keepOwner {
            guard DispatchTime.now() < end else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
        let drained = try launcher.status().action
        XCTAssertEqual(drained, .exitWhenIdle)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try launcher.status().pid, original.pid)
        try request("createSession", fd: pending)
        XCTAssertEqual(try launcher.status().panes, 1)
        XCTAssertEqual(try launcher.status().action, .keepOwner)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try launcher.status().pid, original.pid)
        try launcher.stop(launcher.status())
    }

    func testStartDuringReservationAndAfterWithdrawal() async throws {
        let paths = try fixture()
        let launcher = try start(paths)
        let helper = Bundle(for: DaemonFixture.self).bundleURL.deletingLastPathComponent().appendingPathComponent("misttyd")
        let gui = DaemonLauncher(fixtureRoot: paths.directory, helper: helper, role: .gui)
        let first = try XCTUnwrap(launcher.negotiate(Hello(role: .gui, build: "2.0.0"))?.welcome)
        let reserved = paths.directory + "/reserved"
        let withdrawn = paths.directory + "/withdrawn"
        for path in [reserved, withdrawn] {
            try Data().write(to: URL(filePath: path + ".pause"))
        }
        try XCTUnwrap(launcher.takeConnection()).close()
        func waitForPhase(_ path: String) async throws {
            let deadline = DispatchTime.now() + 4
            while !FileManager.default.fileExists(atPath: path) {
                guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await waitForPhase(reserved)
        XCTAssertThrowsError(try gui.connect()) { error in
            XCTAssertEqual(error as? Handshake.Failure, .retiring)
        }
        XCTAssertThrowsError(try gui.negotiate(Hello(role: .gui, codec: "untested"))) { error in
            XCTAssertTrue(error is Handshake.Incompatibility)
        }
        let queued = UnixSocket.connect(path: paths.gui)
        guard queued >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(queued) }
        async let duringReservation = gui.connectOrStart(.GUI)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(unlink(reserved), 0)
        let deadline = DispatchTime.now() + 1
        while [paths.gui, paths.cli].contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(UnixSocket.sendFrame(fd: queued, payload: try JSONEncoder().encode(Hello(role: .gui))))
        let bytes = try XCTUnwrap(UnixSocket.receiveFrame(fd: queued, maxSize: Handshake.maxSize, deadline: .now() + 2))
        XCTAssertEqual(try JSONDecoder().decode(Handshake.Reply.self, from: bytes).error, .retiring)
        try await waitForPhase(withdrawn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cli))
        async let afterWithdrawal = launcher.connectOrStart(.CLI)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertThrowsError(try SocketOwner.reserve(paths: paths))
        XCTAssertEqual(unlink(withdrawn), 0)
        defer {
            try? gui.takeConnection()?.close()
            if let status = try? launcher.status() { try? launcher.stop(status) }
        }
        let (guiWelcome, cliWelcome) = try await (duringReservation, afterWithdrawal)
        XCTAssertNotNil(guiWelcome.attachment)
        XCTAssertNotEqual(guiWelcome.epoch, first.epoch)
        XCTAssertEqual(guiWelcome.epoch, cliWelcome.epoch)
        XCTAssertEqual(try launcher.status().panes, 0)
    }

    func testReadmissionAfterFailedIdleCommit() throws {
        let paths = try fixture()
        let launcher = try start(paths)
        let first = try XCTUnwrap(launcher.negotiate(Hello(role: .gui, build: "2.0.0"))?.welcome)
        let original = try Data(contentsOf: URL(filePath: paths.recovery))
        XCTAssertEqual(chmod(paths.recovery, 0o644), 0)
        try XCTUnwrap(launcher.takeConnection()).close()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try Data(contentsOf: URL(filePath: paths.recovery)), original)
        let next = try XCTUnwrap(launcher.negotiate(Hello(role: .gui))?.welcome)
        XCTAssertEqual(first.epoch, next.epoch)
        XCTAssertNotEqual(first.attachment, next.attachment)
        XCTAssertEqual(chmod(paths.recovery, 0o600), 0)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try launcher.status().action, .keepOwner)
        try XCTUnwrap(launcher.takeConnection()).close()
        let deadline = DispatchTime.now() + 5
        while [paths.gui, paths.cli].contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            guard DispatchTime.now() < deadline else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cli))
        let checkpoint = try Data(contentsOf: URL(filePath: paths.recovery))
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceSnapshot.self, from: checkpoint), .empty)
    }

    func testIdleMarkerCannotAuthorizeRestoringSessions() async throws {
        let paths = try fixture()
        let session = SessionSnapshot(id: 1, name: "fixture", directory: URL(filePath: paths.directory),
                                      lastActivatedAt: Date(), tabs: [])
        let window = WindowSnapshot(id: 1, sessions: [session], activeSessionID: 1)
        var saved = WorkspaceSnapshot(version: 2, windows: [window], activeWindowID: 1)
        saved.idleUpgrade = true
        let bytes = try JSONEncoder().encode(saved)
        try bytes.write(to: URL(filePath: paths.recovery))
        XCTAssertEqual(chmod(paths.recovery, 0o600), 0)
        let helper = Bundle(for: DaemonFixture.self).bundleURL.deletingLastPathComponent().appendingPathComponent("misttyd")
        let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: helper)
        do {
            _ = try await launcher.connectOrStart(.CLI)
            try launcher.stop(launcher.status())
            XCTFail("Restored sessions without explicit consent")
        } catch Startup.recovery {}
        XCTAssertEqual(try Data(contentsOf: URL(filePath: paths.recovery)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
    }

    func testFailedWithdrawalCanBeRetried() throws {
        let paths = try fixture()
        let owner = try SocketOwner.acquire(paths: paths)
        let socket = try owner.listen(gui: true)
        withExtendedLifetime(socket) {
            XCTAssertEqual(chmod(paths.directory, 0o500), 0)
            XCTAssertFalse(owner.withdrawEndpoints())
            XCTAssertTrue(FileManager.default.fileExists(atPath: paths.gui))
            XCTAssertEqual(chmod(paths.directory, 0o700), 0)
            XCTAssertTrue(owner.withdrawEndpoints())
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
        }
    }

    func testPolicyAndVersionOrdering() {
        XCTAssertEqual(UpgradePolicy.decide(activeSessions: 1, attached: false, newerBundle: true), .keepOwner)
        XCTAssertEqual(UpgradePolicy.decide(activeSessions: 0, attached: true, newerBundle: true), .keepOwner)
        XCTAssertEqual(UpgradePolicy.decide(activeSessions: 0, attached: false, newerBundle: false), .keepOwner)
        XCTAssertEqual(UpgradePolicy.decide(activeSessions: 0, attached: false, newerBundle: true), .exitWhenIdle)
        XCTAssertTrue(UpgradePolicy.isNewer("0.10.1", than: "0.9.2"))
        for version in ["invalid", "0.9.1", "0.9.2", "0.9.2.0", "0.9.2beta", "1..0"] {
            XCTAssertFalse(UpgradePolicy.isNewer(version, than: "0.9.2"))
        }
    }
}
