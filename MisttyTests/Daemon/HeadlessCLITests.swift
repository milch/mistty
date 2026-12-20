import Darwin
@testable import Mistty
import MisttyShared
import XCTest

class HeadlessCLIFixture: XCTestCase {
    struct Target: Decodable {
        let id: Int
        let window: Int
        let epoch: UUID
        let instance: UUID
        var flags: [String] { ["--epoch", epoch.uuidString, "--instance", instance.uuidString] }
    }

    func start() throws -> DaemonPaths {
        let root = "/private/tmp/mistty-\(UUID())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(atPath: root) }
        let paths = DaemonPaths(fixtureRoot: root)
        let daemon = try DaemonFixture.server(root: root)
        addTeardownBlock {
            if daemon.isRunning { daemon.terminate() }
            daemon.waitUntilExit()
        }
        let end = DispatchTime.now() + 5
        while true {
            let fd = UnixSocket.connect(path: paths.cli)
            if fd >= 0 {
                close(fd)
                return paths
            }
            guard daemon.isRunning, DispatchTime.now() < end else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
    }

    func startPane(_ command: String = "/bin/cat") throws -> DaemonPaths {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try cli(paths, ["session", "create", "--directory", paths.directory, "--exec", command])
        return paths
    }

    func connectGUI(_ paths: DaemonPaths) throws -> (Welcome, FileHandle) {
        let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: URL(filePath: "/dev/null"), role: .gui)
        let deadline = DispatchTime.now() + 4
        while DispatchTime.now() < deadline {
            do {
                let welcome = try XCTUnwrap(launcher.connect())
                return (welcome, try XCTUnwrap(launcher.takeConnection()))
            } catch Handshake.Failure.busy { usleep(5000) }
        }
        throw DaemonFixture.Failure.timeout
    }

    @discardableResult
    func cli(_ paths: DaemonPaths, _ args: [String], status: Int32 = 0) throws -> Data {
        let process = Process()
        process.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("MisttyCLI")
        DaemonFixture.isolate(process, root: paths.directory)
        process.environment?["MISTTY_SOCKET"] = paths.cli
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        defer { watchdog.cancel() }
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == status else {
            XCTFail("\(args.prefix(2)) exited \(process.terminationStatus), expected \(status)")
            throw DaemonFixture.Failure.exit(process.terminationStatus)
        }
        return data
    }

    func call<T: Decodable>(_ paths: DaemonPaths, _ args: [String], as: T.Type) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: cli(paths, args))
    }

    func request(_ paths: DaemonPaths, _ object: [String: Any]) throws -> Data {
        let fd = UnixSocket.connect(path: paths.cli)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(fd) }
        let payload = try JSONSerialization.data(withJSONObject: object)
        XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: payload))
        return try XCTUnwrap(UnixSocket.receiveFrame(fd: fd, maxSize: 65536, deadline: .now() + 3))
    }

    func failure(_ frame: Data) throws -> (error: MisttyIPC.ErrorCode, message: String) {
        XCTAssertEqual(frame.first, 1)
        let failure = try XCTUnwrap(MisttyIPC.decodeWireError(Data(frame.dropFirst())))
        return (failure.code, failure.message)
    }

    func grid(_ paths: DaemonPaths, containing marker: String) throws -> String {
        let end = DispatchTime.now() + 5
        while true {
            let text = try call(paths, ["pane", "get-text"], as: GetTextResponse.self).text
            if text.contains(marker) { return text }
            guard DispatchTime.now() < end else { throw DaemonFixture.Failure.timeout }
            usleep(10_000)
        }
    }
}

final class HeadlessCLITests: HeadlessCLIFixture {
    func testV1AndCheckedWrites() throws {
        let first = try start()
        try cli(first, ["window", "create"])
        try cli(first, ["session", "create"])
        let old = try call(first, ["pane", "active"], as: Target.self)
        try cli(first, ["window", "close", "1"])

        let paths = try start()
        try cli(paths, ["window", "create"])
        let echo = #"sh -c 'stty -echo; echo sentinel; cat'"#
        try cli(paths, ["session", "create", "--exec", echo])
        let target = try call(paths, ["pane", "get", "1"], as: Target.self)
        XCTAssertEqual(old.id, target.id)
        XCTAssertNotEqual(old.epoch, target.epoch)
        XCTAssertNotEqual(old.instance, target.instance)
        let fd = UnixSocket.connect(path: paths.gui)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(fd) }
        XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: try JSONEncoder().encode(Hello(role: .probe))))
        let welcome = try XCTUnwrap(UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 2))
        XCTAssertEqual(try JSONDecoder().decode(Handshake.Reply.self, from: welcome).welcome?.epoch, target.epoch)
        try cli(paths, ["pane", "run-command", "bad", "--instance", target.instance.uuidString], status: EX_USAGE)
        try cli(paths, ["pane", "send-keys", "bad", "--epoch", target.epoch.uuidString], status: EX_USAGE)
        _ = try grid(paths, containing: "sentinel")
        try cli(paths, ["pane", "send-keys", "stale", "--pane", "1"] + old.flags, status: 3)
        try cli(paths, ["pane", "run-command", "stale", "--epoch", old.epoch.uuidString,
                        "--instance", target.instance.uuidString], status: 3)
        let stale = try request(paths, ["method": "sendKeys", "v": 1, "paneId": 1, "keys": "wrong",
                                        "epoch": target.epoch.uuidString, "instance": old.instance.uuidString])
        let checkedWrite = try failure(stale)
        XCTAssertEqual(checkedWrite.error, .invalidArgument)
        for bad in [["instance": target.instance.uuidString], ["epoch": target.epoch.uuidString],
                    ["epoch": "bad", "instance": target.instance.uuidString]] {
            var fields: [String: Any] = bad
            fields["v"] = 1
            fields["method"] = "runCommand"
            fields["command"] = "wrong"
            fields["paneId"] = 0
            let response = try request(paths, fields)
            XCTAssertEqual(try failure(response).error, .invalidArgument)
        }
        let legacyTarget = try call(paths, ["pane", "active"], as: PaneResponse.self).id
        try cli(paths, ["pane", "run-command", "legacy", "--pane", "1"])
        try cli(paths, ["pane", "send-keys", "hé $"] + target.flags)
        try cli(paths, ["pane", "run-command", "HOME"] + target.flags)
        let grid = try grid(paths, containing: "hé $HOME")
        XCTAssertTrue(grid.contains("sentinel"))
        let received = try XCTUnwrap(grid.components(separatedBy: "sentinel\n").last)
        let replacement = (id: target.id, received: received.components(separatedBy: "hé $HOME")[0])
        XCTAssertEqual(legacyTarget, replacement.id)
        XCTAssertEqual(replacement.received, "legacy\n")
        try cli(paths, ["window", "close", "1"])
    }

    func testWorkspaceCommands() throws {
        let paths = try start()
        try cli(paths, ["session", "create"], status: 3)
        try cli(paths, ["pane", "active"], status: 2)
        try cli(paths, ["window", "create"])
        try cli(paths, ["window", "create"])
        try cli(paths, ["session", "create", "--window", "1", "--name", "left"])
        try cli(paths, ["session", "create", "--name", "right"])
        XCTAssertEqual(try call(paths, ["pane", "active"], as: Target.self).window, 2)
        try cli(paths, ["window", "focus", "1"])
        let first = try call(paths, ["pane", "active"], as: Target.self)
        XCTAssertEqual(first.window, 1)
        let split = try call(paths, ["pane", "create", "--tab", "1", "--direction", "horizontal"], as: Target.self)
        XCTAssertEqual(split.epoch, first.epoch)
        XCTAssertNotEqual(split.instance, first.instance)
        try cli(paths, ["pane", "send-keys", "stale"] + first.flags, status: 3)
        let moved = try call(paths, ["pane", "focus", "--direction", "left"], as: Target.self)
        XCTAssertEqual(moved.instance, first.instance)
        try cli(paths, ["pane", "resize", "\(first.id)", "--direction", "right", "--amount", "10"])
        let snapshot = try call(paths, ["debug", "state"], as: WorkspaceSnapshot.self)
        XCTAssertEqual(snapshot.activeWindowID, first.window)
        guard case let .split(.horizontal, _, _, ratio) = snapshot.windows.first?.sessions.first?.tabs.first?.layout
        else { return XCTFail("Missing split") }
        XCTAssertEqual(ratio, 0.6, accuracy: 0.001)
        try cli(paths, ["pane", "close", "\(split.id)"])
        try cli(paths, ["session", "reparent", "1", "--directory", paths.directory])
        let tab = try call(paths, ["tab", "create", "--session", "1"], as: TabResponse.self)
        try cli(paths, ["tab", "rename", "\(tab.id)", "second"])
        XCTAssertEqual(try call(paths, ["tab", "get", "\(tab.id)"], as: TabResponse.self).title, "second")
        try cli(paths, ["tab", "close", "\(tab.id)"])
        try cli(paths, ["session", "close", "1"])
        try cli(paths, ["window", "close", "1"])
        try cli(paths, ["window", "close", "2"])
        XCTAssertTrue(try call(paths, ["window", "list"], as: [WindowResponse].self).isEmpty)
    }

    func testLiveGridAndPopupReload() throws {
        let paths = try start()
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try cli(paths, ["window", "create"])
        try cli(paths, ["session", "create"])
        try cli(paths, ["window", "create"])
        let command = #"sh -c 'echo offscreen; seq 1 40; echo visible; cat'"#
        try cli(paths, ["session", "create", "--exec", command])
        XCTAssertFalse(try grid(paths, containing: "visible").contains("offscreen"))
        try "[[popup]]\nname = 'test'\ncommand = 'cat'\n".write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"])
        let popup = try call(paths, ["popup", "toggle", "test"], as: PopupResponse.self)
        XCTAssertEqual(popup.window, 2)
        XCTAssertTrue(popup.isVisible)
        try "[bad".write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"], status: 1)
        let hidden = try call(paths, ["popup", "toggle", "test"], as: PopupResponse.self)
        XCTAssertFalse(hidden.isVisible)
        XCTAssertEqual(hidden.paneId, popup.paneId)
        let all = try call(paths, ["popup", "list"], as: [PopupResponse].self)
        XCTAssertEqual(all.map(\.id), [popup.id])
        try cli(paths, ["popup", "close", "\(popup.id)"])
        let adhoc = try call(paths, ["popup", "open", "--exec", "cat", "--session", "1"], as: PopupResponse.self)
        XCTAssertEqual(adhoc.window, 1)
        try cli(paths, ["window", "close", "2"])
        try cli(paths, ["window", "close", "1"])
    }

    func testVersionDistinguishesDaemonFromAttachedGUI() throws {
        let paths = try start()
        func version() throws -> String { String(decoding: try cli(paths, ["version"]), as: UTF8.self) }
        let detached = try version()
        XCTAssertTrue(detached.contains("misttyd: "), detached)
        XCTAssertTrue(detached.contains("Mistty.app: not attached"), detached)
        let (_, socket) = try connectGUI(paths)
        defer { try? socket.close() }
        let attached = try version()
        XCTAssertTrue(attached.contains("Mistty.app: \(Handshake.build)"), attached)
        XCTAssertTrue(attached.contains("misttyd: "), attached)
    }

    func testFramingAndMissingTargets() throws {
        let paths = try start()
        let legacy = try request(paths, ["method": "getPane", "id": 9])
        XCTAssertEqual(legacy.first, 1)
        XCTAssertEqual(String(decoding: legacy.dropFirst(), as: UTF8.self), "Pane 9 not found")
        let malformed = try request(paths, ["v": 1])
        XCTAssertEqual(malformed, Data([1]) + Data("Invalid request format".utf8))
        let unknown = try request(paths, ["v": 1, "method": "showSettings"])
        XCTAssertEqual(try failure(unknown).error, .operationFailed)
        XCTAssertTrue(try failure(unknown).message.contains("GUI"))
        let version = try request(paths, ["method": "getVersion"])
        XCTAssertEqual(version.first, 0)
        _ = try JSONDecoder().decode(VersionResponse.self, from: version.dropFirst())
        let fd = UnixSocket.connect(path: paths.cli)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        defer { close(fd) }
        XCTAssertTrue(UnixSocket.writeAll(fd: fd, data: Data([1, 0, 0, 1])))
        XCTAssertNil(UnixSocket.readExact(fd: fd, count: 1, deadline: .now() + 2))
    }

    @MainActor
    func testDirectModeWireCompatibility() async throws {
        let service = MisttyIPCService(windowsStore: WindowsStore())
        for version in [0, 1] {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
            let client = pair[0], server = pair[1]
            defer { close(client) }
            var fields: [String: Any] = ["method": "runCommand", "command": "ignored", "paneId": 9]
            if version > 0 { fields["v"] = version }
            let payload = try JSONSerialization.data(withJSONObject: fields)
            XCTAssertTrue(UnixSocket.sendFrame(fd: client, payload: payload))
            let response = await Task.detached {
                defer { close(server) }
                CLIRequest.serve(server, timeoutMessage: "timeout") { request, reply in
                    IPCListener.dispatch(service: service, method: request.method, params: request.params, reply: reply)
                }
                return UnixSocket.receiveFrame(fd: client, maxSize: 4096, deadline: .now() + 2)
            }.value
            let frame = try XCTUnwrap(response)
            if version == 0 {
                XCTAssertEqual(frame, Data([1]) + Data("Pane 9 not found".utf8))
            } else {
                XCTAssertEqual(try failure(frame).error, .entityNotFound)
            }
        }
    }

    @MainActor
    func testDirectModeRejectsCheckedWrites() async {
        let service = MisttyIPCService(windowsStore: WindowsStore())
        for method in ["sendKeys", "runCommand", "checkedSendKeys", "checkedRunCommand"] {
            let done = XCTestExpectation(description: method)
            let fields: [String: Any] = ["paneId": 1, "epoch": UUID().uuidString, "instance": UUID().uuidString]
            IPCListener.dispatch(service: service, method: method, params: fields) { _, error in
                XCTAssertEqual((error as NSError?)?.code, MisttyIPC.ErrorCode.invalidArgument.rawValue)
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 2)
        }
    }
}
