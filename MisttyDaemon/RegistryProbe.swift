#if DEBUG
import Foundation
import MisttyShared
import MisttyDaemonCore
import os

struct RegistryProbe {
    let root: URL
    var bundle: URL { root.appendingPathComponent("Fixture.app") }

    func launcher(login: Bool = false, agent: String? = nil) -> JobLauncher {
        JobLauncher(paths: DaemonPaths(fixtureRoot: root.path, dev: true), home: root,
                    name: "fixture", shell: login ? "/bin/zsh" : "/bin/sh", temp: root.path,
                    session: ["PROJECT_SENTINEL": "ignored", "PATH": "/project/bin",
                              "MISTTY_PANE_ID": "99", "MISTTY_BIN_DIR": "/project/bin",
                              "MISTTY_SOCKET": "/project/stale", "SSH_AUTH_SOCK": agent ?? root.path,
                              "LANG": "fr_FR.UTF-8", "HOME": "/project", "SHELL": "/bin/false"],
                    useLogin: login)
    }

    private struct ShellLaunch: Encodable {
        let argv: [String]
        let inject: String?
        let rcfile: String?
        let env: String?
        let xdg: String?
    }

    private struct Report: Encodable {
        let shells: [String: ShellLaunch]
        let initialInputCount: Int
        let initialCells: [Int]
        let env: [String: String]
        let pane: PaneIdentity
        let exitsAfterDoubleClose: Int
        let root: String
        let command: [String]
        let loginEnvironment: [String: String]
        let freshEnvironment: [String: String]
        let sshExec: Bool
        let cwd: Bool
        let usedLastSize: Bool
        let directArgs: [String]
    }

    func launch() throws -> Data {
        let pane = PaneIdentity(id: 42)
        let exits = OSAllocatedUnfairLock(initialState: 0)
        let registry = PaneRegistry(epoch: UUID()) { _, event in
            if case .exited = event { exits.withLock { $0 += 1 } }
        }
        func until(_ ready: () throws -> Bool) throws {
            let end = ContinuousClock.now + .seconds(2)
            while try !ready() {
                guard ContinuousClock.now < end else { throw POSIXError(.ETIMEDOUT) }
                usleep(5000)
            }
        }
        let cwd = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        let settings = try launcher().prepare(LaunchRequest(
            pane: pane, directory: cwd, command: #"printf 'once%s\n' OK; pwd"#, mode: .shell, bundleURL: bundle))
        try registry.start(pane, settings: settings)
        guard let worker = registry.worker(pane) else { throw WorkspaceError.notFound }
        try until { try worker.text().contains(cwd.path) }
        let cut = try worker.snapshot()
        _ = try worker.snapshot()
        try worker.write(Data("printf 'still%s\\n' ALIVE\n".utf8))
        try until { try worker.text().contains("stillALIVE") }
        let text = try worker.text()
        registry.close(pane)
        registry.close(pane)
        try until { exits.withLock { $0 > 0 } }

        let files = FileManager.default
        let resources = bundle.appendingPathComponent("Contents/Resources")
        let config = root.appendingPathComponent(".config/mistty")
        for path in ["terminfo/78", "ghostty/shell-integration/zsh", "shims/claude", "shims/codex"] {
            try files.createDirectory(at: resources.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try files.createDirectory(at: config, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent(".hushlogin"))
        try Data().write(to: resources.appendingPathComponent("terminfo/78/xterm-ghostty"))
        try Data("env = OVERRIDE=conf\n".utf8).write(to: config.appendingPathComponent("ghostty.conf"))
        let toml = """
        [integrations]
        claude = false
        [ghostty]
        env = ["OVERRIDE=toml", "MISTTY_PANE_ID=stale", "PWD=/stale"]
        shell-integration-features = "no-title,sudo"
        """
        try Data(toml.utf8).write(to: config.appendingPathComponent("config.toml"))
        let size = GridSize(columns: 110, rows: 27, pixelWidth: 900, pixelHeight: 550)
        let link = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: link, withDestinationURL: cwd)
        let request = LaunchRequest(pane: pane, directory: link, command: "ssh fixture", mode: .exec,
                                    bundleURL: bundle, lastSize: size)
        let paths = DaemonPaths(fixtureRoot: root.path)
        let owner = try SocketOwner.acquire(paths: paths)
        let listener = try owner.listen(gui: false)
        defer { withExtendedLifetime(listener) {} }
        let production = launcher(login: true, agent: paths.cli)
        let login = try production.prepare(request)
        try files.removeItem(at: resources.appendingPathComponent("ghostty/shell-integration/zsh"))
        guard try production.prepare(request).environment["ZDOTDIR"] == nil else {
            throw POSIXError(.EINVAL)
        }
        try files.removeItem(at: config.appendingPathComponent("config.toml"))
        try files.removeItem(at: resources.appendingPathComponent("shims"))
        try Data("""
            env = OVERRIDE=conf
            env = "PAYLOAD={"ok":true}"
            command = direct:/bin/echo $HOME
            """.utf8)
            .write(to: config.appendingPathComponent("ghostty.conf"))
        let refreshed = try production.prepare(request)
        let bash = resources.appendingPathComponent("ghostty/shell-integration/bash")
        try files.createDirectory(at: bash, withIntermediateDirectories: true)
        try Data().write(to: bash.appendingPathComponent("ghostty.bash"))
        let commands = [
            "login": "/opt/homebrew/bin/bash -l",
            "bash": #""/Applications/My Tools/bash" --noprofile --norc --rcfile "/a b/rc" -l -- -c 'a b'"#,
            "quoted": #"shell:"/Applications/My Tools/bash" --rcfile "/a b/rc""#,
            "outer": #""bash --rcfile "/my rc" -l""#,
            "outerNu": #""nu --login --config "/my rc"""#,
            "init": #"bash --init-file '/my rc' -i"#,
            "nu": #"nu --login --config "/a b/config.nu" - --command"#,
            "direct": "direct:bash -l -- $HOME",
            "directNu": "direct:nu --login",
            "posix": "bash --posix",
            "command": "bash --norc -ic 'echo hi'",
            "apple": "/bin/bash -l",
            "nuCommand": "nu --command exit",
            "nuLsp": "nu --lsp",
            "nuShort": "nu -ic exit",
        ]
        let shells = try commands.mapValues { command in
            try Data("command = \(command)\n".utf8).write(to: config.appendingPathComponent("ghostty.conf"))
            let launch = try production.prepare(request)
            let env = launch.environment
            return ShellLaunch(argv: Array(launch.argv.dropFirst(4)), inject: env["GHOSTTY_BASH_INJECT"],
                               rcfile: env["GHOSTTY_BASH_RCFILE"], env: env["ENV"],
                               xdg: env["GHOSTTY_SHELL_INTEGRATION_XDG_DIR"])
        }
        return try JSONEncoder().encode(Report(
            shells: shells,
            initialInputCount: text.components(separatedBy: "onceOK").count - 1,
            initialCells: [Int(cut.size.columns), Int(cut.size.rows)],
            env: settings.environment, pane: pane, exitsAfterDoubleClose: exits.withLock { $0 },
            root: root.path, command: login.argv, loginEnvironment: login.environment,
            freshEnvironment: refreshed.environment, sshExec: login.initialBytes == Data("exec ssh fixture\n".utf8),
            cwd: text.contains(cwd.path), usedLastSize: login.size == size, directArgs: refreshed.argv))
    }

    func workspace() async throws -> Data {
        let handshake = Handshake()
        let service = WorkspaceService(handshake: handshake, launcher: launcher(), bundleURL: bundle)
        var checks: [String: Bool] = [:]
        @discardableResult
        func send(_ command: WorkspaceCommand) async throws -> WorkspaceState {
            try await service.execute(WorkspaceRequest(id: UUID(), baseRevision: service.revision,
                                                       command: command)).state
        }
        func until(_ ready: () async throws -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(2)
            while try await !ready() {
                guard ContinuousClock.now < end else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        try await send(.createWindow())
        let second = root.appendingPathComponent("second")
        let create = WorkspaceCommand.createSession(window: 1, name: "second", directory: second)
        do {
            try await send(create)
        } catch let error as POSIXError where error.code == .ENOENT {
            checks["failure"] = await service.revision == 1
        }
        let created = try await send(.createSession(window: 1, name: "one", directory: root,
                                                    exec: "/bin/sleep 10"))
        guard let original = created.activePane?.identity, let worker = await service.worker(original)
        else { throw WorkspaceError.notFound }
        let stream = PaneSubscription()
        let cut = try worker.subscribe(generation: UUID(), to: stream)
        checks["epoch"] = cut.cursor.epoch == handshake.epoch && cut.cursor.pane == original
        worker.unsubscribe(stream)
        checks["detached"] = await service.worker(original) === worker && kill(worker.pid, 0) == 0

        let popup = PopupDefinition(name: "wait", command: "printf 'one'; printf 'two'; exit 17",
                                    closeOnExit: false)
        let opened = try await send(.openPopup(session: 1, definition: popup))
        guard let visible = opened.activeSession?.activePopup, let popupWorker = await service.worker(visible.pane.identity)
        else { throw WorkspaceError.notFound }
        try await until { await service.state.activeSession?.activePopup?.pane.exitStatus == 17 }
        checks["shellWrap"] = try popupWorker.text().contains("onetwo")
        checks["wait"] = try popupWorker.text().contains("Press any key to close")
        let resized = GridSize(columns: 91, rows: 25, pixelWidth: 0, pixelHeight: 0)
        try popupWorker.resize(resized)
        checks["waitResize"] = try popupWorker.snapshot().size == resized
        try popupWorker.write(Data("x".utf8))
        try await until { await service.state.activeSession?.popups.isEmpty == true }
        checks["dismiss"] = await service.worker(visible.pane.identity) == nil

        let running = PopupDefinition(name: "run", command: "/bin/sleep 10", shellWrap: false)
        let launched = try await service.generated(.togglePopup(session: 1, definition: running)).state
        guard let live = launched.activeSession?.activePopup, let job = await service.worker(live.pane.identity)
        else { throw WorkspaceError.notFound }
        try await send(.hidePopup(live.id))
        checks["hidden"] = await service.worker(live.pane.identity) === job && kill(job.pid, 0) == 0
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        try await send(create)
        _ = try await service.generated(.closeWindow(1))
        checks["closed"] = await service.worker(original) == nil && worker.foregroundGroup() == -1
            && job.foregroundGroup() == -1
        let before = await service.revision
        guard chmod(second.path, 0) == 0 else { throw POSIXError(.EACCES) }
        do {
            _ = try await service.generated(.reopenWindow)
        } catch let error as POSIXError where error.code == .EACCES {
            let empty = await service.state.windows.isEmpty
            checks["released"] = await service.workerCount == 0
            checks["rollback"] = await service.revision == before && empty
        }
        guard chmod(second.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        let reopened = try await send(.reopenWindow)
        guard let replacement = reopened.activePane?.identity, let new = await service.worker(replacement)
        else { throw WorkspaceError.notFound }
        checks["reopened"] = replacement.id == original.id && replacement != original && worker !== new

        checks["reopenedShell"] = try new.snapshot().cursor.pane == replacement
        let tab = try await send(.createTab(session: reopened.sessions[0].id, exec: "/usr/bin/true"))
        try await until { await service.state.panes.count == reopened.panes.count }
        checks["command"] = tab.panes.count == reopened.panes.count + 1
        let ssh = try await send(.createSession(window: reopened.windows[0].id, name: "ssh", directory: root,
                                                sshCommand: "/usr/bin/true"))
        try await until { await service.state.panes.count == reopened.panes.count }
        checks["ssh"] = ssh.panes.count == reopened.panes.count + 1
        try new.write(Data("exit\n".utf8))
        try await until { await service.worker(replacement) == nil }
        checks["normalExit"] = await service.state.panes.count == 1
        try await send(.closeWindow(reopened.windows[0].id))
        return try JSONEncoder().encode(checks)
    }
}

extension RegistryProbe {
    func attention() async throws -> Data {
        let handshake = Handshake()
        let service = WorkspaceService(handshake: handshake, launcher: launcher(), bundleURL: bundle)
        let cli = CLIService(workspace: service)
        _ = try await service.generated(.createWindow())
        for _ in 0..<2 {
            _ = try await service.generated(.createSession(window: 1, name: "repo", directory: root, exec: "cat"))
        }
        let panes = await service.state.panes
        let first = panes[0].identity, second = panes[1].identity
        guard let worker = await service.worker(first) else { throw WorkspaceError.notFound }
        func send(_ method: String, _ pane: PaneIdentity, _ fields: [String: Any]) async throws -> Data {
            let request: [String: Any] = ["method": method, "paneId": pane.id, "instance": pane.instance.uuidString]
            let bytes = try JSONSerialization.data(withJSONObject: request.merging(fields) { _, new in new })
            guard let request = CLIRequest(bytes) else { throw WorkspaceError.invalidOperation }
            return try await cli.handle(request)
        }
        func register(_ pane: PaneIdentity) async throws -> String {
            guard let worker = await service.worker(pane) else { throw WorkspaceError.notFound }
            let bytes = try await send("registerAgent", pane, ["pid": worker.pid, "agent": "codex"])
            guard let generation = try JSONDecoder().decode([String: String].self, from: bytes)["generation"]
            else { throw WorkspaceError.notFound }
            return generation
        }
        let generation = try await register(first)
        let other = try await register(second)
        guard let old = try handshake.negotiate(Hello(role: .gui)).attachment else { throw WorkspaceError.notFound }
        await service.focus(first, attachment: old)
        _ = try await send("reportAgent", first, ["generation": generation, "status": "needs-input"])
        let viewed = await service.state.panes[0].attention
        handshake.revoke(old)
        await service.focus(first, attachment: old)
        _ = try await send("reportAgent", first, ["generation": generation, "status": "done"])
        _ = try await send("reportAgent", second, ["generation": other, "status": "done"])
        let displayed = await service.state.panes[0].attention.sequence
        let cwd = root.appendingPathComponent("a b", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        let bytes = "\u{7}\u{1b}]2;building\u{7}\u{1b}]7;\(cwd.absoluteString)\u{7}\u{1b}]9;4;1;42\u{7}\u{1b}]9;offline\u{7}"
        try worker.apply(.output(Data(bytes.utf8)))
        let deadline = ContinuousClock.now + .seconds(2)
        while await service.state.panes[0].attention.notificationBody == nil {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let new = try handshake.negotiate(Hello(role: .gui)).attachment else { throw WorkspaceError.notFound }
        await service.review(first, through: displayed, attachment: new)
        var events = await service.subscribe().makeAsyncIterator()
        guard let initial = await events.next() else { throw WorkspaceError.notFound }
        let pane = initial.state.panes[0]
        let effects = pane.processTitle == "building" && pane.currentWorkingDirectory?.path == cwd.path
            && pane.progress == TerminalProgress(state: 1, percent: 42) && pane.bellSequence != nil
            && pane.attention.notificationTitle == "building"
        try worker.apply(.output(Data("\u{1b}]9;live\u{7}".utf8)))
        guard let live = await events.next() else { throw WorkspaceError.notFound }
        let sequence = live.state.panes[0].attention.sequence
        await service.review(first, through: sequence, attachment: old)
        await service.review(first, through: pane.attention.sequence, attachment: new)
        let stillUnread = await service.state.panes[0].attention.unread
        await service.review(first, through: sequence, attachment: new)
        let reviewed = await service.state.panes[0].attention
        _ = try await service.generated(.closeWindow(1))
        _ = try await service.generated(.reopenWindow)
        let replacement = await service.state.panes[0].identity
        guard first.id == replacement.id, first != replacement else { throw WorkspaceError.invalidOperation }
        _ = try await register(replacement)
        var accepted = false
        for target in [first, replacement] {
            do {
                _ = try await send("reportAgent", target, ["generation": generation, "status": "done"])
                accepted = true
            } catch let error as NSError where error.code == MisttyIPC.ErrorCode.invalidArgument.rawValue {}
        }
        _ = try await service.generated(.closeWindow(2))
        func summary(_ value: PaneAttention) -> [String: Any] {
            ["status": value.status?.rawValue as Any, "unread": value.unread, "order": value.order as Any]
        }
        return try JSONSerialization.data(withJSONObject: [
            "first": summary(pane.attention), "second": summary(initial.state.panes[1].attention),
            "oldLaunchAccepted": accepted, "bannersOnAttach": initial.liveBanner == nil ? 0 : 1,
            "liveBanner": live.liveBanner == first, "viewed": viewed.status == .needsInput && !viewed.unread,
            "reviewed": stillUnread && !reviewed.unread && reviewed.status == .done, "effects": effects,
        ])
    }
}
#endif
