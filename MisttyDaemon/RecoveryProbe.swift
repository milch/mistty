#if DEBUG
import Foundation
import MisttyDaemonCore
import MisttyShared

extension RegistryProbe {
    private var paths: DaemonPaths { DaemonPaths(fixtureRoot: root.path, dev: true) }
    private var file: URL { URL(filePath: paths.recovery) }
    private var service: WorkspaceService {
        WorkspaceService(handshake: Handshake(), launcher: launcher(), bundleURL: bundle)
    }

    private func waitFor(_ ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while try !ready() {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func fixtureSnapshot(_ layout: LayoutNodeSnapshot, name: String = "fixture") -> WorkspaceSnapshot {
        let session = SessionSnapshot(id: 8, name: name, directory: root, sshCommand: "false",
                                      lastActivatedAt: Date(), tabs: [TabSnapshot(id: 7, layout: layout)])
        let window = WindowSnapshot(id: 5, sessions: [session], activeSessionID: 8)
        return WorkspaceSnapshot(version: 2, windows: [window], activeWindowID: 5)
    }

    func oversizedImport() async throws -> Data {
        let owner = try SocketOwner.acquire(paths: paths)
        let workspace = service
        let sentinel = root.appendingPathComponent("resume-ran")
        let config = root.appendingPathComponent(".config/mistty")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("""
            [[restore.command]]
            match = "fixture"
            strategy = "echo resumed >> $HOME/resume-ran"
            """.utf8).write(to: config.appendingPathComponent("config.toml"))
        let command = CapturedProcess(executable: "fixture", argv: ["fixture"])
        let leaf = LayoutNodeSnapshot.leaf(pane: PaneSnapshot(id: 1, captured: command))
        let oversized = fixtureSnapshot(leaf, name: String(repeating: "\n", count: 9 * 1024 * 1024))
        var checks = [String: Bool]()
        do {
            _ = try await workspace.initialize(owner: owner, intent: .GUI) { oversized }
        } catch let error as POSIXError where error.code == .EFBIG {
            checks["rejected"] = true
        }
        checks["noLaunch"] = !FileManager.default.fileExists(atPath: sentinel.path)
        checks["noCheckpoint"] = !FileManager.default.fileExists(atPath: file.path)
        checks["noPublication"] = await workspace.revision == 0
        let small = fixtureSnapshot(leaf)
        let ghostty = config.appendingPathComponent("ghostty.conf")
        try Data("command = direct:/nonexistent/mistty-fixture\n".utf8).write(to: ghostty)
        do {
            _ = try await workspace.initialize(owner: owner, intent: .GUI) { oversized }
        } catch let error as POSIXError {
            checks["sizeBeforeSpawn"] = error.code == .EFBIG
        }
        do {
            _ = try await workspace.initialize(owner: owner, intent: .GUI) { small }
        } catch {
            let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
            checks["discarded"] = !files.contains { $0.hasPrefix(file.lastPathComponent) }
        }
        try FileManager.default.removeItem(at: ghostty)
        checks["retry"] = try await workspace.initialize(owner: owner, intent: .GUI) { small } == .import
        checks["waitForListener"] = !FileManager.default.fileExists(atPath: sentinel.path)
        await workspace.startRestoredCommands()
        try await waitFor { FileManager.default.fileExists(atPath: sentinel.path) }
        _ = try await workspace.generated(.closeWindow(5))
        return try JSONEncoder().encode(checks)
    }

    private func lostWorkspace(_ owner: SocketOwner) async throws -> PaneIdentity {
        let first = service
        guard try await first.initialize(owner: owner, intent: .CLI) == .initialize else {
            throw WorkspaceError.invalidOperation
        }
        _ = try await first.generated(.createWindow())
        let opened = try await first.generated(.createSession(window: 1, name: "one", directory: root,
                                                              exec: "/bin/sleep 30"))
        guard let old = opened.state.activePane?.identity, let worker = await first.worker(old) else {
            throw WorkspaceError.notFound
        }
        try await waitFor { ForegroundProcessResolver.current(foregroundPgid: worker.foregroundGroup())?.executable == "sleep" }
        _ = try await first.generated(.renameSession(1, "captured"))
        return old
    }

    func recovery() async throws -> Data {
        struct Report: Encodable {
            let original, unansweredCheckpoint: Data
            let old, restored: PaneIdentity
            let liveResumeCount: Int
            let required, choose, restoredOnce, liveWins, reopened: Bool
        }
        let owner = try SocketOwner.acquire(paths: paths)
        let old = try await lostWorkspace(owner)
        let original = try Data(contentsOf: file)
        let config = root.appendingPathComponent(".config/mistty")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("""
            [[restore.command]]
            match = "sleep"
            strategy = "echo cold >> $HOME/count"
            """.utf8).write(to: config.appendingPathComponent("config.toml"))
        let second = service
        let required = try await second.initialize(owner: owner, intent: .CLI) == .recoveryRequired
        let choose = try await second.initialize(owner: owner, intent: .GUI) {
            throw WorkspaceError.invalidOperation
        } == .choose
        let unanswered = try Data(contentsOf: file)
        let decision = try await second.initialize(owner: owner, intent: .restore)
        await second.startRestoredCommands()
        await second.startRestoredCommands()
        let counter = root.appendingPathComponent("count")
        func count() -> Int {
            (try? String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count) ?? 0
        }
        try await waitFor { count() == 1 }
        guard let restored = await second.state.activePane?.identity, let worker = await second.worker(restored)
        else { throw WorkspaceError.notFound }
        var liveWins = true
        for intent in [StartIntent.restore, .fresh, .GUI] {
            if try await second.initialize(owner: owner, intent: intent, importAppKit: {
                throw WorkspaceError.invalidOperation
            }) != .attach { liveWins = false }
        }
        try worker.write(Data("printf 'live%s\\n' OK\n".utf8))
        try await waitFor { try worker.text().contains("liveOK") }
        let liveResumeCount = count() - 1
        try worker.write(Data("/bin/sleep 30\n".utf8))
        try await waitFor { ForegroundProcessResolver.current(foregroundPgid: worker.foregroundGroup())?.executable == "sleep" }
        _ = try await second.generated(.closeWindow(1))
        let reopened = try await second.generated(.reopenWindow)
        try await waitFor { count() == 2 }
        _ = try await second.generated(.closeWindow(2))
        return try JSONEncoder().encode(Report(original: original, unansweredCheckpoint: unanswered,
            old: old, restored: restored, liveResumeCount: liveResumeCount, required: required, choose: choose,
            restoredOnce: decision == .restore, liveWins: liveWins, reopened: reopened.state.activePane?.identity != restored))
    }

    func coldJobs() async throws -> Data {
        let owner = try SocketOwner.acquire(paths: paths)
        let bin = bundle.appendingPathComponent("Contents/Resources/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["claude", "codex"] {
            let stub = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\necho \"$@\" >> \"$HOME/\(name)\"\n".utf8).write(to: stub)
            guard chmod(stub.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        }
        let claude = AgentSessionSnapshot(agent: "claude", sessionID: UUID().uuidString, completion: .unread)
        let codex = AgentSessionSnapshot(agent: "codex", sessionID: UUID().uuidString, completion: .reviewed)
        let ssh = CapturedProcess(executable: "ssh", argv: ["/bin/echo", "ssh fixture"])
        let skipped = CapturedProcess(executable: "other", argv: ["/usr/bin/touch", "forbidden"])
        let missing = root.appendingPathComponent("missing")
        let saved = fixtureSnapshot(.split(direction: .vertical,
            a: .split(direction: .horizontal,
                      a: .leaf(pane: PaneSnapshot(id: 9, directory: missing, captured: ssh, agentSession: claude)),
                      b: .leaf(pane: PaneSnapshot(id: 10, agentSession: codex)), ratio: 0.4),
            b: .split(direction: .horizontal,
                      a: .leaf(pane: PaneSnapshot(id: 11, currentWorkingDirectory: missing, captured: ssh)),
                      b: .leaf(pane: PaneSnapshot(id: 12, captured: skipped)), ratio: 0.5), ratio: 0.6))
        let workspace = service
        var checks = [String: Bool]()
        checks["import"] = try await workspace.initialize(owner: owner, intent: .GUI) { saved } == .import
        await workspace.startRestoredCommands()
        let state = await workspace.state
        guard state.panes.count == 4, let remote = await workspace.worker(state.panes[2].identity),
              let local = await workspace.worker(state.panes[3].identity) else { throw WorkspaceError.notFound }
        let a = root.appendingPathComponent("claude"), b = root.appendingPathComponent("codex")
        try local.write(Data("printf 'local%s\\n' OK\n".utf8))
        try await waitFor {
            try remote.text().contains("ssh fixture") && local.text().contains("localOK")
                && (try? Data(contentsOf: a).isEmpty) == false && (try? Data(contentsOf: b).isEmpty) == false
        }
        checks["claude"] = try String(contentsOf: a, encoding: .utf8) == "--resume \(claude.sessionID)\n"
        checks["codex"] = try String(contentsOf: b, encoding: .utf8) == "resume \(codex.sessionID) --no-daemon\n"
        checks["completion"] = state.panes[0].attention.agentUnread && state.panes[1].attention.status == .idle
            && !state.panes[1].attention.agentUnread
        checks["cwd"] = state.panes[0].directory == root && state.panes[2].currentWorkingDirectory == root
        checks["allowlist"] = !FileManager.default.fileExists(atPath: root.appendingPathComponent("forbidden").path)
        let first = state.panes[0].identity
        guard let agent = await workspace.worker(first) else { throw WorkspaceError.notFound }
        try await waitFor { agent.foregroundGroup() == agent.pid }
        let cli = CLIService(workspace: workspace)
        func hook(_ method: String, _ fields: [String: Any]) async throws -> Data {
            let request: [String: Any] = ["method": method, "paneId": first.id, "instance": first.instance.uuidString]
            let bytes = try JSONSerialization.data(withJSONObject: request.merging(fields) { _, new in new })
            guard let request = CLIRequest(bytes) else { throw WorkspaceError.invalidOperation }
            return try await cli.handle(request)
        }
        let registration = try await hook("registerAgent", ["agent": "claude", "pid": agent.pid])
        guard let generation = try JSONDecoder().decode([String: String].self, from: registration)["generation"]
        else { throw WorkspaceError.notFound }
        _ = try await hook("reportAgent", ["hook": "SessionStart", "generation": generation,
                                           "sessionID": claude.sessionID, "status": "idle"])
        checks["bound"] = await workspace.state.panes[0].attention.agentUnread
        let tab = try await workspace.generated(.createTab(session: 8))
        checks["ids"] = tab.state.activeTab?.id == 8 && tab.state.activePane?.id == 13
        _ = try await workspace.generated(.closeWindow(5))
        let reopened = try await workspace.generated(.reopenWindow)
        try await waitFor { (try? String(contentsOf: a, encoding: .utf8).split(separator: "\n").count) == 2 }
        checks["pending"] = reopened.state.panes[0].agentSession == claude && reopened.state.panes[1].agentSession == codex
        _ = try await workspace.generated(.closeWindow(6))
        return try JSONEncoder().encode(checks)
    }
}

extension RegistryProbe {
    func checkpoint() async throws -> Data {
        let owner = try SocketOwner.acquire(paths: paths)
        let store = CheckpointStore(owner: owner)
        var checks = [String: Bool]()
        for (key, raw) in [("partial", #"{"version":2,"windows":["#),
                           ("unknown", #"{"version":99}"#), ("unsafe", #"{"version":2,"windows":[]}"#)] {
            let bytes = Data(raw.utf8)
            try bytes.write(to: file)
            guard chmod(file.path, key == "unsafe" ? 0o644 : 0o600) == 0 else { throw POSIXError(.EACCES) }
            let decision = try await service.initialize(owner: owner, intent: .fresh)
            checks[key] = try decision == .refuse && Data(contentsOf: file) == bytes
        }
        try Data(#"{"version":1,"sessions":[]}"#.utf8).write(to: file)
        guard chmod(file.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        checks["migration"] = try store.load()?.windows.first?.id == 1
        try store.save(fixtureSnapshot(.leaf(pane: PaneSnapshot(id: 1))))
        let original = try Data(contentsOf: file)
        let config = root.appendingPathComponent(".config/mistty")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let ghostty = config.appendingPathComponent("ghostty.conf")
        try Data("command = direct:/nonexistent/mistty-fixture\n".utf8).write(to: ghostty)
        let failed = service
        do {
            _ = try await failed.initialize(owner: owner, intent: .restore)
        } catch {
            let count = await failed.workerCount
            checks["interrupted"] = try count == 0 && Data(contentsOf: file) == original
        }
        try FileManager.default.removeItem(at: ghostty)
        let workspace = service
        checks["fresh"] = try await workspace.initialize(owner: owner, intent: .fresh) == .fresh
        checks["empty"] = try store.load() == .empty
        var info = stat()
        checks["private"] = lstat(file.path, &info) == 0 && info.st_mode & 0o7777 == 0o600 && info.st_uid == geteuid()
        checks["isolated"] = !FileManager.default.fileExists(atPath: DaemonPaths(fixtureRoot: root.path).recovery)
        _ = try await workspace.generated(.createWindow())
        let change = try await workspace.generated(.createSession(window: 1, name: "test", directory: root))
        guard let pane = change.state.activePane?.identity, let worker = await workspace.worker(pane)
        else { throw WorkspaceError.notFound }
        let before = try Data(contentsOf: file)
        let corrupted = Data("partial".utf8)
        try corrupted.write(to: file)
        do {
            _ = try await workspace.generated(.closeWindow(1))
        } catch {
            checks["conflict"] = try Data(contentsOf: file) == corrupted
            checks["stillLive"] = await workspace.worker(pane) === worker && kill(worker.pid, 0) == 0
        }
        try before.write(to: file)
        try worker.write(Data("printf 'secret%s\\n' TEXT\n".utf8))
        try await waitFor { try worker.text().contains("secretTEXT") }
        _ = try await workspace.update(pane, .title("secretTITLE"))
        _ = try await workspace.update(pane, .directory(config))
        try await waitFor {
            guard let tab = try store.load()?.windows.first?.sessions.first?.tabs.first,
                  case .leaf(let saved) = tab.layout else { return false }
            return saved.currentWorkingDirectory == config
        }
        checks["metadata"] = true
        checks["privacy"] = try !String(contentsOf: file, encoding: .utf8).contains("secret")
        let extra = try await workspace.generated(.createTab(session: 1))
        guard let exiting = extra.state.activePane?.identity, let child = await workspace.worker(exiting)
        else { throw WorkspaceError.notFound }
        let twoPanes = try Data(contentsOf: file)
        try corrupted.write(to: file)
        try child.write(Data("exit 17\n".utf8))
        let deadline = ContinuousClock.now + .seconds(2)
        while await workspace.state.activePane?.exitStatus != 17 {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(5))
        }
        try twoPanes.write(to: file)
        try await waitFor { try store.load()?.windows.first?.sessions.first?.tabs.count == 1 }
        checks["exitRetry"] = await workspace.worker(exiting) == nil
        _ = try await workspace.update(pane, .directory(root))
        _ = try await workspace.generated(.closeWindow(1))
        checks["closed"] = try store.load() == .empty
        try await Task.sleep(for: .milliseconds(1100))
        checks["late"] = try store.load() == .empty
        checks["noImport"] = try await service.initialize(owner: owner, intent: .GUI) {
            throw WorkspaceError.invalidOperation
        } == .initialize
        return try JSONEncoder().encode(checks)
    }
}
#endif
