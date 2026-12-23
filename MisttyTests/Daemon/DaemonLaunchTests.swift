import Darwin
@testable import Mistty
import MisttyShared
import XCTest
import os

final class DaemonLaunchTests: XCTestCase {
    private static var helper: URL {
        Bundle(for: DaemonFixture.self).bundleURL.deletingLastPathComponent().appendingPathComponent("misttyd")
    }

    private func fixture() throws -> String {
        let root = "/private/tmp/mistty-\(UUID())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let helper = Self.helper
        addTeardownBlock {
            let launcher = DaemonLauncher(fixtureRoot: root, helper: helper)
            if let status = try? launcher.status() { try? launcher.stop(status) }
            try FileManager.default.removeItem(atPath: root)
        }
        return root
    }

    @discardableResult
    private func cli(_ root: String, _ args: [String], success: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("MisttyCLI")
        process.environment = ["MISTTY_FIXTURE_ROOT": root]
        if args.first == "agent" {
            process.environment?["MISTTY_SOCKET"] = DaemonPaths(fixtureRoot: root).cli
            process.environment?["MISTTY_PANE_ID"] = "1"
            process.environment?["MISTTY_PANE_INSTANCE"] = UUID().uuidString
        }
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        defer { watchdog.cancel() }
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus == 0, success, "\(args.prefix(2))")
        return String(decoding: output, as: UTF8.self)
    }

    func testAgentNameUsesPackagedBundleIdentifier() throws {
        let app = URL(filePath: try fixture()).appendingPathComponent("Mistty-dev.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        for id in ["com.mistty.app", "com.mistty.app.dev"] {
            let plist = try PropertyListEncoder().encode(["CFBundleIdentifier": id])
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            XCTAssertEqual(try DaemonAgent.name(in: app), id + ".misttyd")
        }
    }

    func testAgentTransfersStartupChannelAndRejectsConcurrentStart() throws {
        let listener = NSXPCListener.anonymous()
        let delegate = DaemonAgentListener { intent, channel, environment in
            XCTAssertEqual(intent, .restore)
            XCTAssertEqual(environment, ["LANG": "en_US.UTF-8"])
            Startup.ready.send(fd: channel.fileDescriptor)
        }
        listener.delegate = delegate
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(delegate) {}
        }
        var pair = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        func launch() throws {
            try DaemonAgent.launch(.restore, channel: pair[1], environment: ["LANG": "en_US.UTF-8"],
                                   connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        }
        try launch()
        XCTAssertEqual(UnixSocket.receiveFrame(fd: pair[0], maxSize: 64, deadline: .now() + 2), Data("ready".utf8))
        XCTAssertThrowsError(try launch()) { XCTAssertEqual($0 as? Startup, .racing) }
    }

    func testDaemonEnabledByDefault() throws {
        let root = try fixture()
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        XCTAssertTrue(MisttyConfig.default.daemonEnabled)
        XCTAssertTrue(try MisttyConfig.loadThrowing(from: config).daemonEnabled)
        XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("daemon start"))

        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        for contents in ["", "font_size = 14", "[daemon]", "[daemon]\nenabled = true"] {
            try contents.write(to: config, atomically: true, encoding: .utf8)
            XCTAssertTrue(try MisttyConfig.loadThrowing(from: config).daemonEnabled)
            XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("daemon start"))
        }
    }

    func testMalformedConfigCannotEnableDaemon() throws {
        let root = try fixture()
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        for contents in ["[daemon]\nenabled=false\n[broken", "[daemon]\nenabled='false'", "daemon=false"] {
            try contents.write(to: config, atomically: true, encoding: .utf8)
            XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("Fixture is unavailable"))
        }
    }

    func testDirectModeSurvivesConfigSave() throws {
        let root = try fixture()
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        let direct = try MisttyConfig.parse("[daemon]\nenabled = false")
        XCTAssertFalse(direct.daemonEnabled)
        try direct.save(to: config)
        XCTAssertFalse(try MisttyConfig.loadThrowing(from: config).daemonEnabled)
        XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("Fixture is unavailable"))
    }

    func testRaceRecoveryAndVariantIsolation() async throws {
        let root = try fixture()
        let dev = DaemonPaths(fixtureRoot: root, dev: true)
        let release = DaemonPaths(fixtureRoot: root)
        XCTAssertNotEqual(dev.cli, release.cli)
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[daemon]\nenabled = true".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertTrue(try MisttyConfig.loadThrowing(from: config).daemonEnabled)
        try cli(root, ["agent", "register", "claude", "1"], success: false)
        try cli(root, ["daemon", "status"], success: false)
        let missing = try cli(root, ["pane", "active"], success: false)
        XCTAssertTrue(missing.contains("daemon start"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.lock))
        try cli(root, ["daemon", "start", "--fresh", "--restore"], success: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.lock))
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        let startedPIDs = try await withThrowingTaskGroup(of: pid_t.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let welcome = try await launcher.connectOrStart(.CLI)
                    XCTAssertNil(welcome.attachment)
                    let status = try launcher.status()
                    XCTAssertEqual(welcome.epoch, status.epoch)
                    return status.pid
                }
            }
            var result = Set<pid_t>()
            for try await pid in group { result.insert(pid) }
            return result
        }
        XCTAssertEqual(startedPIDs.count, 1)
        try cli(root, ["window", "create"])
        try cli(root, ["daemon", "stop"], success: false)
        try cli(root, ["session", "create"])
        let before = try launcher.status()
        XCTAssertEqual(before.panes, 1)
        XCTAssertEqual(getsid(before.pid), before.pid)
        try "[daemon]\nenabled = false".write(to: config, atomically: true, encoding: .utf8)
        try cli(root, ["daemon", "start", "--fresh"])
        let unconfirmed = try cli(root, ["daemon", "stop"], success: false)
        XCTAssertTrue(unconfirmed.contains("1 pane"))
        XCTAssertEqual(try launcher.status().epoch, before.epoch)
        try cli(root, ["window", "create"])
        XCTAssertEqual(try launcher.status().panes, 1)
        XCTAssertThrowsError(try launcher.stop(before)) {
            XCTAssertEqual($0 as? Handshake.Failure, .changed)
        }
        try cli(root, ["session", "create"])
        XCTAssertThrowsError(try launcher.stop(before))
        XCTAssertEqual(try launcher.status().panes, 2)
        let saved = try Data(contentsOf: URL(filePath: release.recovery))
        XCTAssertEqual(kill(before.pid, SIGKILL), 0)
        let end = DispatchTime.now() + 3
        while kill(before.pid, 0) == 0 && DispatchTime.now() < end { usleep(10_000) }
        XCTAssertTrue(try cli(root, ["daemon", "start"], success: false).contains("--restore"))
        XCTAssertEqual(try Data(contentsOf: URL(filePath: release.recovery)), saved)
        try cli(root, ["daemon", "start", "--restore"])
        XCTAssertNotEqual(try launcher.status().epoch, before.epoch)
        XCTAssertEqual(try launcher.status().panes, 2)
        try cli(root, ["daemon", "stop", "--yes", "--discard"])
        let empty = try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(contentsOf: URL(filePath: release.recovery)))
        XCTAssertTrue(empty.windows.isEmpty)
    }

    @MainActor
    func testDisabledGUIAcquiresStaleSocketButRespectsLiveDaemon() async throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        func publish() throws {
            let owner = try SocketOwner.acquire(paths: paths)
            let gui = try owner.listen(gui: true)
            let cli = try owner.listen(gui: false)
            try withExtendedLifetime((gui, cli)) {
                XCTAssertNil(try MisttyMain.acquireDirectOwner(enabled: false, paths: paths))
            }
        }
        try publish()
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.gui))
        XCTAssertNil(try MisttyMain.acquireDirectOwner(enabled: true, paths: paths))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.gui))
        let direct = try XCTUnwrap(MisttyMain.acquireDirectOwner(enabled: false, paths: paths))
        XCTAssertEqual(direct.paths.cli, paths.cli)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cli))
    }

    func testDisabledModeAutoLaunchAfterStopButNotLoss() async throws {
        let root = try fixture()
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        try MisttyConfig.parse("[daemon]\nenabled = false").save(to: config)
        let paths = DaemonPaths(fixtureRoot: root)
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        _ = try await launcher.connectOrStart(.CLI)
        try cli(root, ["window", "create"])
        try cli(root, ["session", "create"])
        let pid = try launcher.status().pid
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        let end = DispatchTime.now() + 3
        while kill(pid, 0) == 0 && DispatchTime.now() < end { usleep(10_000) }
        XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("daemon start"))
        try cli(root, ["daemon", "start"], success: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.gui))
        XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("daemon start"))
        try cli(root, ["daemon", "start", "--restore"])
        try cli(root, ["daemon", "stop", "--yes"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cli))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
        XCTAssertTrue(try cli(root, ["pane", "active"], success: false).contains("Fixture is unavailable"))
    }

    func testConfirmedStopPreservesReplacedEndpoint() async throws {
        let root = try fixture()
        let paths = DaemonPaths(fixtureRoot: root)
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        _ = try await launcher.connectOrStart(.CLI)
        XCTAssertEqual(unlink(paths.cli), 0)
        let replacement = Data("replacement".utf8)
        try replacement.write(to: URL(filePath: paths.cli))
        try launcher.stop(launcher.status())
        XCTAssertEqual(try Data(contentsOf: URL(filePath: paths.cli)), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gui))
    }

    func testGUIImportsOnlyOnFirstInitialization() async throws {
        let root = try fixture()
        let paths = DaemonPaths(fixtureRoot: root)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper, role: .gui) {
            reads.withLock { $0 += 1 }
            let window = WindowSnapshot(id: 99, sessions: [], activeSessionID: nil)
            return try JSONEncoder().encode(WorkspaceSnapshot(version: 2, windows: [window], activeWindowID: 99))
        }
        let welcome = try await launcher.connectOrStart(.GUI)
        XCTAssertNotNil(welcome.attachment)
        let socket = try XCTUnwrap(launcher.takeConnection())
        XCTAssertNil(launcher.takeConnection())
        XCTAssertEqual(try launcher.status().epoch, welcome.epoch)
        XCTAssertTrue(try cli(root, ["window", "list"]).contains("99"))
        try cli(root, ["daemon", "status"])
        do {
            _ = try await launcher.connectOrStart(.GUI)
            XCTFail("Second GUI attached")
        } catch Handshake.Failure.busy {}
        try socket.close()
        let status = try launcher.status()
        try launcher.stop(status)
        let end = DispatchTime.now() + 3
        while kill(status.pid, 0) == 0 && DispatchTime.now() < end { usleep(10_000) }
        let restarted = try await launcher.connectOrStart(.GUI)
        XCTAssertNotEqual(restarted.epoch, welcome.epoch)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertFalse(try cli(root, ["window", "list"]).contains("99"))
        XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
    }

    func testOversizedImportLeavesNoWorkspace() async throws {
        let root = try fixture()
        let paths = DaemonPaths(fixtureRoot: root)
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper, role: .gui) {
            Data(count: Int(MisttyIPC.maxMessageSize) + 1)
        }
        do {
            _ = try await launcher.connectOrStart(.GUI)
            XCTFail("Accepted oversized import")
        } catch Startup.invalid {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.recovery))
        XCTAssertThrowsError(try launcher.status())
    }

    @MainActor
    func testDirectListenerExcludesOtherOwnersAndRestarts() async throws {
        let paths = DaemonPaths(fixtureRoot: try fixture())
        let listener = IPCListener(service: MisttyIPCService(windowsStore: WindowsStore()))
        for _ in 0..<2 {
            try listener.start(owner: SocketOwner.acquire(paths: paths))
            XCTAssertThrowsError(try SocketOwner.acquire(paths: paths))
            let launcher = DaemonLauncher(fixtureRoot: paths.directory, helper: Self.helper)
            do {
                _ = try await launcher.connectOrStart(.fresh)
                XCTFail("Daemon replaced direct owner")
            } catch Startup.direct {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.recovery))
            let fd = UnixSocket.connect(path: paths.cli)
            XCTAssertGreaterThanOrEqual(fd, 0)
            close(fd)
            listener.stop()
        }
    }

    func testRestoredAgentsReportAttentionAfterTransientRegistrationFailure() async throws {
        let root = try fixture()
        let home = URL(filePath: root)
        let contents = home.appendingPathComponent("Mistty.app/Contents")
        let resources = contents.appendingPathComponent("Resources")
        let integrations = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Integrations")
        let files = FileManager.default
        try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try files.copyItem(at: integrations, to: resources)
        let helperCLI = Self.helper.deletingLastPathComponent().appendingPathComponent("MisttyCLI")
        func executable(_ url: URL, _ script: String) throws {
            try ("#!/bin/bash\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try executable(contents.appendingPathComponent("MacOS/mistty-cli"), """
            if [[ $2 == register ]] && mkdir "$HOME/first-$MISTTY_PANE_ID" 2>/dev/null; then exit 1; fi
            exec "\(helperCLI.path)" "$@"
            """)
        let config = home.appendingPathComponent(".config/mistty")
        try files.createDirectory(at: config, withIntermediateDirectories: true)
        let agents = ["codex", "claude"]
        let panes = try agents.enumerated().map { index, name in
            let session = AgentSessionSnapshot(agent: name, sessionID: UUID().uuidString)
            try executable(home.appendingPathComponent(name), """
                echo started >> "$HOME/starts-\(name)"
                [[ "$*" == *"\(session.sessionID)"* ]] || exit 1
                [[ "$*" == *"\(name == "codex" ? "hooks.UserPromptSubmit=" : "--plugin-dir")"* ]] || exit 1
                printf '{"hook_event_name":"UserPromptSubmit","session_id":"\(session.sessionID)"}' |
                    "$MISTTY_AGENT_CLI" agent hook \(name)
                exec /bin/cat
                """)
            return LayoutNodeSnapshot.leaf(pane: PaneSnapshot(id: index + 1, agentSession: session))
        }
        let overrides = agents.map { "env = MISTTY_REAL_\($0.uppercased())=\(root)/\($0)" }
        try overrides.joined(separator: "\n").write(to: config.appendingPathComponent("ghostty.conf"),
                                                    atomically: true, encoding: .utf8)
        let layout = LayoutNodeSnapshot.split(direction: .horizontal, a: panes[0], b: panes[1], ratio: 0.5)
        let session = SessionSnapshot(id: 1, name: "fixture", directory: home, lastActivatedAt: Date(),
                                      tabs: [TabSnapshot(id: 1, layout: layout)])
        let window = WindowSnapshot(id: 1, sessions: [session], activeSessionID: 1)
        let snapshot = WorkspaceSnapshot(version: 2, windows: [window], activeWindowID: 1)
        let file = DaemonPaths(fixtureRoot: root).recovery
        try JSONEncoder().encode(snapshot).write(to: URL(filePath: file))
        XCTAssertEqual(chmod(file, 0o600), 0)
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        _ = try await launcher.connectOrStart(.restore)
        let end = ContinuousClock.now + .seconds(5)
        for (index, name) in agents.enumerated() {
            let id = String(index + 1)
            var pane: PaneResponse
            repeat {
                try await Task.sleep(for: .milliseconds(50))
                pane = try JSONDecoder().decode(PaneResponse.self, from: Data(cli(root, ["pane", "get", id]).utf8))
            } while pane.status != .working && ContinuousClock.now < end
            if pane.status != .working { XCTFail(try cli(root, ["pane", "get-text", "--pane", id])) }
            XCTAssertEqual(pane.agent, name)
            XCTAssertEqual(pane.status, .working)
            XCTAssertEqual(access(root + "/first-" + id, F_OK), 0)
            XCTAssertEqual(try String(contentsOfFile: root + "/starts-" + name, encoding: .utf8), "started\n")
        }
    }

    func testRestoredAgentRegistersAfterDelayedSiblingLaunch() async throws {
        let root = try fixture()
        let home = URL(filePath: root)
        let bin = home.appendingPathComponent("Mistty.app/Contents/Resources/bin")
        let agent = bin.appendingPathComponent("codex")
        let cli = Self.helper.deletingLastPathComponent().appendingPathComponent("MisttyCLI")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try """
            #!/bin/sh
            echo "$$" >> "$HOME/attempts"
            if "\(cli.path)" agent register codex $$ >/dev/null; then
                touch "$HOME/registered"
            else
                touch "$HOME/rejected"
            fi
            exec /bin/cat
            """.write(to: agent, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(agent.path, 0o700), 0)
        let agentSession = AgentSessionSnapshot(agent: "codex", sessionID: UUID().uuidString)
        let layout = LayoutNodeSnapshot.split(direction: .horizontal,
            a: .leaf(pane: PaneSnapshot(id: 1, agentSession: agentSession)),
            b: .leaf(pane: PaneSnapshot(id: 2)), ratio: 0.5)
        let session = SessionSnapshot(id: 1, name: "fixture", directory: home, lastActivatedAt: Date(),
                                      tabs: [TabSnapshot(id: 1, layout: layout)])
        let window = WindowSnapshot(id: 1, sessions: [session], activeSessionID: 1)
        let snapshot = WorkspaceSnapshot(version: 2, windows: [window], activeWindowID: 1)
        let file = DaemonPaths(fixtureRoot: root).recovery
        try JSONEncoder().encode(snapshot).write(to: URL(filePath: file))
        XCTAssertEqual(chmod(file, 0o600), 0)
        try Data().write(to: home.appendingPathComponent("delay-second-launch"))
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        let welcome = try await launcher.connectOrStart(.restore)
        let end = ContinuousClock.now + .seconds(5)
        while access(root + "/registered", F_OK) != 0, access(root + "/rejected", F_OK) != 0,
              ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(access(root + "/registered", F_OK), 0)
        XCTAssertEqual(access(root + "/rejected", F_OK), -1)
        XCTAssertEqual(access(root + "/delay-second-launch", F_OK), -1)
        let attached = try await launcher.connectOrStart(.restore)
        XCTAssertEqual(welcome.epoch, attached.epoch)
        XCTAssertEqual(try launcher.status().panes, 2)
        XCTAssertEqual(try String(contentsOfFile: root + "/attempts", encoding: .utf8).split(separator: "\n").count, 1)
    }

    @MainActor
    func testEndAllIgnoresTitleAndProgressButRejectsSameCountReplacement() async throws {
        let root = try fixture()
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        _ = try await launcher.connectOrStart(.CLI)
        try cli(root, ["window", "create"])
        try cli(root, ["session", "create"])
        let gui = DaemonLauncher(fixtureRoot: root, helper: Self.helper, role: .gui)
        let welcome = try XCTUnwrap(gui.connect())
        let replica = WorkspaceReplica()
        let client = DaemonClient()
        defer { client.disconnect() }
        try await client.attach(welcome: welcome, connection: XCTUnwrap(gui.takeConnection()), replica: replica)
        let previous = try launcher.status()
        let first = try XCTUnwrap(replica.state.activePane?.identity)
        try await replica.send(.closeWindow(1))
        try await replica.send(.reopenWindow)
        let replacement = try XCTUnwrap(replica.state.activePane?.identity)
        XCTAssertEqual(first.id, replacement.id)
        XCTAssertNotEqual(first.instance, replacement.instance)
        XCTAssertEqual(try launcher.status().panes, previous.panes)
        XCTAssertThrowsError(try launcher.stop(previous)) {
            XCTAssertEqual($0 as? Handshake.Failure, .changed)
        }
        let confirmation = try launcher.status()
        try cli(root, ["pane", "run-command", #"printf "\033]2;new-title\007\033]9;4;1;45\007""#])
        let deadline = ContinuousClock.now + .seconds(3)
        while try launcher.status().revision < confirmation.revision + 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(try launcher.status().revision, confirmation.revision + 2)
        try launcher.stop(confirmation)
    }

    func testSavedStopRefusesLegacyDaemonWithoutEndingJobs() throws {
        let root = try fixture()
        try cli(root, ["daemon", "start"])
        try cli(root, ["window", "create"])
        try cli(root, ["session", "create"])
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        let status = try launcher.status()
        let payload = try JSONEncoder().encode(status)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        legacy.removeValue(forKey: "supportsSavedStop")
        let previous = try JSONDecoder().decode(DaemonStatus.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertThrowsError(try launcher.stop(previous, preservingWorkspace: true)) {
            XCTAssertEqual($0 as? Startup, .savedStopUnavailable)
        }
        XCTAssertEqual(try launcher.status().epoch, status.epoch)
    }

    func testCLIStopOffersRecoveryWithNewJobsAndFreshConfig() throws {
        let root = try fixture()
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        try cli(root, ["daemon", "start"])
        try cli(root, ["window", "create"])
        try cli(root, ["session", "create", "--name", "recover-me"])
        try cli(root, ["pane", "create", "--tab", "1", "--direction", "vertical"])
        let before = try launcher.status()
        func activePane() throws -> HeadlessCLIFixture.Target {
            let response = try cli(root, ["pane", "active"])
            return try JSONDecoder().decode(HeadlessCLIFixture.Target.self, from: Data(response.utf8))
        }
        let original = try activePane()
        XCTAssertTrue(try cli(root, ["daemon", "stop"], success: false).contains("2 pane"))
        XCTAssertEqual(try launcher.status().epoch, before.epoch)
        try cli(root, ["daemon", "stop", "--yes"])
        XCTAssertThrowsError(try launcher.status())
        let config = URL(filePath: root).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[[popup]]\nname = \"new-config\"\ncommand = \"/bin/cat\"".write(to: config, atomically: true, encoding: .utf8)
        XCTAssertTrue(try cli(root, ["daemon", "start"], success: false).contains("--restore"))
        try cli(root, ["daemon", "start", "--restore"])
        let restored = try launcher.status()
        XCTAssertNotEqual(restored.epoch, before.epoch)
        XCTAssertEqual(restored.panes, 2)
        XCTAssertTrue(try cli(root, ["session", "list"]).contains("recover-me"))
        let current = try activePane()
        XCTAssertEqual(current.id, original.id)
        XCTAssertNotEqual(current.instance, original.instance)
        try cli(root, ["popup", "toggle", "new-config"])
        try cli(root, ["daemon", "stop", "--yes"])
        try cli(root, ["daemon", "start", "--fresh"])
        XCTAssertEqual(try launcher.status().panes, 0)
    }

    func testStopWaitsForAlreadyClosingJobs() throws {
        let root = try fixture()
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        try cli(root, ["daemon", "start"])
        try cli(root, ["window", "create"])
        let command = #"/bin/sh -c 'trap "" HUP; echo $$ > "$HOME/job"; exec /bin/sleep 10'"#
        try cli(root, ["session", "create", "--exec", command])
        let file = URL(filePath: root).appendingPathComponent("job")
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline { usleep(5000) }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try cli(root, ["window", "close", "1"])
        let status = try launcher.status()
        XCTAssertEqual(status.panes, 0)
        XCTAssertEqual(kill(pid, 0), 0)
        try launcher.stop(status)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testFailedStopKeepsJobsAvailable() async throws {
        let root = try fixture()
        let launcher = DaemonLauncher(fixtureRoot: root, helper: Self.helper)
        _ = try await launcher.connectOrStart(.CLI)
        try cli(root, ["window", "create"])
        try cli(root, ["session", "create"])
        let status = try launcher.status()
        let path = DaemonPaths(fixtureRoot: root).recovery
        XCTAssertEqual(chmod(path, 0o644), 0)
        defer { _ = chmod(path, 0o600) }
        XCTAssertThrowsError(try launcher.stop(status)) {
            XCTAssertEqual($0 as? Handshake.Failure, .shutdownFailed)
        }
        XCTAssertEqual(try launcher.status().panes, 1)
        XCTAssertTrue(try cli(root, ["pane", "active"]).contains(status.epoch.uuidString))
    }
}
