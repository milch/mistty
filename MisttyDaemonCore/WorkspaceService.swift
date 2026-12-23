import Foundation
import MisttyShared

package actor WorkspaceService {
    private let model: WorkspaceModel
    private(set) var stopping = false
    private var checkpoint: CheckpointStore?
    private var lastSaved: WorkspaceSnapshot?
    private var pendingExits: Set<PaneIdentity> = []
    private var pendingRestore: [(PaneIdentity, Data)] = []
    private var metadataTask: Task<Void, Never>?
    let handshake: Handshake
    package nonisolated let clipboard: ClipboardBroker
    var panes: PaneMultiplexer?
    var terminalFocus: (pane: PaneIdentity, attachment: UUID, stream: PaneSubscription?)?
    lazy var agents = AgentMonitor(model: model, handshake: handshake) { [weak self] launch in
        Task { await self?.agentExited(launch) }
    }
    private var config: DaemonConfig

    package nonisolated let epoch: UUID
    let launcher: JobLauncher
    let bundleURL: URL
    private let daemonVersion: String
    private let bundleIdentifier: String
    var version: VersionResponse {
        VersionResponse(version: daemonVersion, bundleIdentifier: bundleIdentifier,
                        daemonBuild: Handshake.build, guiBuild: handshake.attachedBuild)
    }
    var popups: [PopupDefinition] { config.popups }
    private lazy var registry = PaneRegistry(epoch: epoch, handshake: handshake, clipboard: clipboard,
                                             policy: config.terminal) { [weak self] pane, event in
        Task { await self?.handle(pane, event) }
    }

    package init(handshake: Handshake, launcher: JobLauncher, bundleURL: URL) {
        model = WorkspaceModel(home: launcher.home)
        self.handshake = handshake
        clipboard = ClipboardBroker(handshake: handshake)
        epoch = handshake.epoch
        self.launcher = launcher
        self.bundleURL = bundleURL
        let info = Bundle(url: bundleURL)?.infoDictionary
        daemonVersion = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        bundleIdentifier = info?["CFBundleIdentifier"] as? String ?? "unknown"
        config = (try? DaemonConfig(home: launcher.home, bundleURL: bundleURL)) ?? DaemonConfig()
    }

    deinit { metadataTask?.cancel() }

    package func initialize(owner: SocketOwner, intent: StartIntent,
                            importAppKit: @Sendable () throws -> WorkspaceSnapshot? = { nil }) throws -> StartDecision {
        guard checkpoint == nil, revision == 0 else { return .attach }
        let store = CheckpointStore(owner: owner)
        let saved: WorkspaceSnapshot?
        do { saved = try store.load() }
        catch { return .refuse }
        let status: CheckpointState = saved.map { $0.windows.isEmpty ? .empty : .populated } ?? .absent
        let idleUpgrade = saved?.idleUpgrade == true && saved?.windows.allSatisfy { $0.sessions.isEmpty } == true
        let decision = idleUpgrade && intent != .fresh ? StartDecision.restore
            : Recovery.decide(owner: .missing, checkpoint: status, intent: intent)
        var snapshot: WorkspaceSnapshot
        switch decision {
        case .initialize, .fresh: snapshot = .empty
        case .import:
            snapshot = try importAppKit() ?? WorkspaceSnapshot(
                version: WorkspaceSnapshot.currentVersion,
                windows: [WindowSnapshot(id: 1, sessions: [], activeSessionID: nil)], activeWindowID: 1)
        case .restore:
            guard let saved else { return .refuse }
            snapshot = saved
        case .choose, .refuse, .recoveryRequired, .attach: return decision
        }
        snapshot.idleUpgrade = nil
        checkpoint = store
        defer { if revision == 0 { checkpoint = nil } }
        try model.restore(snapshot) { next in
            let staged = decision == .restore && !idleUpgrade ? nil : try checkpoint?.stage(snapshot)
            let commands = snapshot.commands(using: .load(home: launcher.home))
            try registry.reconcile(from: state, to: next, command: nil, bundleURL: bundleURL,
                                   launcher: launcher) {
                try staged?.commit()
            }
            for pane in next.panes {
                if let input = LaunchRequest.InputMode.shell.initialInput(commands[pane.id]) {
                    pendingRestore.append((pane.identity, Data(input.utf8)))
                }
            }
            trackPendingAgents(in: next.panes)
        }
        lastSaved = snapshot
        metadataTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await self?.flushMetadata()
            }
        }
        return decision
    }

    package func startRestoredCommands() {
        let pending = pendingRestore
        pendingRestore.removeAll()
        for (identity, bytes) in pending {
            worker(identity)?.startRestoredCommand(bytes)
        }
    }

    private var upgradeAction: UpgradeAction {
        guard registry.count == 0, pendingExits.isEmpty, registry.closing.wait(timeout: .now()) == .success else { return .keepOwner }
        return handshake.upgradeAction(activeSessions: state.sessions.count)
    }

    func retireIfIdle(admission: AttachmentServer.Admission) -> Bool {
        guard !stopping, upgradeAction == .exitWhenIdle, let checkpoint, admission.reserveIdle() else { return false }
        do {
            var snapshot = try state.snapshot(capture: capture)
            if !snapshot.windows.isEmpty { snapshot.idleUpgrade = true }
            try checkpoint.save(snapshot)
        } catch {
            admission.resume()
            return false
        }
        stopping = true
        metadataTask?.cancel()
        return true
    }

    func manage(stop: DaemonStatus?, preserveWorkspace: Bool) async throws(Handshake.Failure) -> DaemonStatus {
        let current = DaemonStatus(epoch: epoch, revision: revision, windows: state.windows.count,
                                   panes: state.panes.count, pid: getpid(), action: upgradeAction)
        guard !stopping else { throw .shutdownFailed }
        guard let stop else { return current }
        guard stop.epoch == current.epoch, stop.pid == current.pid, stop.windows == current.windows,
              stop.panes == current.panes, (model.endAllRevision...revision).contains(stop.revision)
        else { throw .changed }
        guard let checkpoint else { throw .shutdownFailed }
        do {
            let snapshot = preserveWorkspace ? try state.snapshot(capture: capture) : .empty
            try checkpoint.save(snapshot)
        } catch { throw .shutdownFailed }
        stopping = true
        metadataTask?.cancel()
        registry.close(state.panes.map(\.identity))
        await withCheckedContinuation { done in
            registry.closing.notify(queue: .global()) { done.resume() }
        }
        return stop
    }

    private func flushMetadata() {
        guard !stopping else { return }
        if config.refreshAppearance() { registry.reloadConfig(config.terminal) }
        for pane in pendingExits { closeExitedPane(pane) }
        guard let checkpoint, !state.tabs.isEmpty, pendingExits.isEmpty else { return }
        do {
            let current = try state.snapshot { pane in
                let saved = capture(pane)
                let remote = saved.captured.map {
                    ForegroundProcessResolver.remoteShellExecutables.contains($0.executable)
                } ?? false
                let agent = worker(pane.identity).flatMap { agents.foregroundAgent($0) }
                let scrollAgent = ForegroundProcessResolver.supportsAgentScroll(agent ?? saved.captured?.executable)
                if remote != (pane.remoteShell ?? false) || scrollAgent != pane.foregroundScrollAgent {
                    _ = try? model.update(pane.identity, .foreground(remoteShell: remote, scrollAgent: scrollAgent))
                }
                return saved
            }
            guard current != lastSaved else { return }
            try checkpoint.save(current)
            lastSaved = current
        } catch {
            return
        }
    }

    func capture(_ pane: WorkspacePane) -> PaneSnapshot {
        let worker = worker(pane.identity)
        let session = agents.restorableSession(pane, worker: worker)
        var process: CapturedProcess?
        if session == nil, let group = worker?.foregroundGroup(), group > 0,
           let current = ForegroundProcessResolver.current(foregroundPgid: group),
           !["mistty-cli", "MisttyCLI"].contains(current.executable) {
            process = CapturedProcess(executable: current.executable, argv: current.argv, pid: current.pid)
        }
        return PaneSnapshot(id: pane.id, directory: pane.directory, currentWorkingDirectory: pane.currentWorkingDirectory,
                            captured: process, agentSession: session)
    }

    private func trackPendingAgents(in panes: [WorkspacePane]) {
        let pending = panes.filter { $0.agentSession != nil }.map(\.identity)
        guard !pending.isEmpty else { return }
        agents.pending.formUnion(pending)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            await self?.expire(pending)
        }
    }

    private func expire(_ panes: [PaneIdentity]) {
        for pane in panes { agents.expire(pane) }
    }

    func install(_ panes: PaneMultiplexer) {
        guard handshake.currentAttachment == panes.attachment else { return }
        self.panes = panes
    }

    func reloadConfig(attachment: UUID? = nil, onAttach: Bool = false) throws {
        if let attachment, attachment != handshake.currentAttachment { throw WorkspaceError.invalidOperation }
        do { config = try DaemonConfig(home: launcher.home, bundleURL: bundleURL) }
        catch { throw MisttyIPC.error(.operationFailed, "Could not reload config.toml") }
        clipboard.invalidatePolicy()
        registry.reloadConfig(config.terminal)
        if !onAttach { panes?.didReload(registry.configRevision) }
    }

    package var workerCount: Int { registry.count }
    package func worker(_ pane: PaneIdentity) -> PaneWorker? { registry.worker(pane) }

    private func handle(_ pane: PaneIdentity, _ event: PaneRegistry.Event) {
        guard let worker = registry.worker(pane) else { return }
        agents.apply(worker, notificationsEnabled: config.notifications)
        if case .effects = event { return }
        agents.remove(pane)
        if case .exited(let status, true) = event {
            _ = try? model.update(pane, .exited(status))
            return
        }
        closeExitedPane(pane)
        if pendingExits.contains(pane), case let .exited(status, _) = event {
            _ = try? model.update(pane, .exited(status))
        }
    }

    private func closeExitedPane(_ pane: PaneIdentity) {
        guard registry.worker(pane) != nil else {
            pendingExits.remove(pane)
            return
        }
        let popup = state.sessions.flatMap(\.popups).first(where: { $0.pane.identity == pane })
        do {
            _ = try generated(popup.map { .closePopup($0.id) } ?? .closePane(pane))
        } catch {
            pendingExits.insert(pane)
        }
    }

    private func prepare(_ command: WorkspaceCommand, from old: WorkspaceState, to next: WorkspaceState) throws {
        var restoring: [Int: String] = [:]
        var reopened: [WorkspacePane] = []
        if case .reopenWindow = command, let window = model.recentlyClosed {
            restoring = window.commands(using: .load(home: launcher.home))
            reopened = next.activeWindow?.sessions.flatMap(\.tabs).flatMap(\.panes) ?? []
        }
        try registry.reconcile(from: old, to: next, command: command, bundleURL: bundleURL,
                               launcher: launcher, restoring: restoring) {
            if let checkpoint {
                let snapshot = try next.snapshot { pane in
                    if pane.agentSession != nil, reopened.contains(where: { $0.identity == pane.identity }) {
                        return PaneSnapshot(id: pane.id, directory: pane.directory,
                                            currentWorkingDirectory: pane.currentWorkingDirectory,
                                            agentSession: pane.agentSession)
                    }
                    return capture(pane)
                }
                try checkpoint.save(snapshot)
                lastSaved = snapshot
            }
        }
        trackPendingAgents(in: reopened)
        for pane in old.panes where registry.worker(pane.identity) == nil {
            pendingExits.remove(pane.identity)
            agents.remove(pane.identity, closing: true)
        }
    }

    package var state: WorkspaceState { model.state }
    package var revision: UInt64 { model.revision }

    func execute(_ request: WorkspaceRequest, attachment: UUID) throws {
        guard handshake.currentAttachment == attachment else { throw WorkspaceError.invalidOperation }
        guard (model.commandRevision...revision).contains(request.baseRevision) else {
            throw WorkspaceError.staleRevision(current: revision)
        }
        _ = try execute(WorkspaceRequest(id: request.id, baseRevision: revision, command: request.command))
    }

    package func execute(_ request: WorkspaceRequest) throws -> WorkspaceChange {
        guard !stopping else { throw WorkspaceError.invalidOperation }
        return try model.execute(request, capture: capture) { try prepare(request.command, from: $0, to: $1) }
    }

    package func generated(_ command: WorkspaceCommand) throws -> WorkspaceChange {
        guard !stopping else { throw WorkspaceError.invalidOperation }
        return try model.generated(command, capture: capture) { try prepare(command, from: $0, to: $1) }
    }

    package func update(_ pane: PaneIdentity, _ event: WorkspacePaneUpdate) throws -> WorkspaceChange {
        try model.update(pane, event)
    }

    package func subscribe() -> AsyncStream<WorkspaceChange> {
        model.subscribe { [weak self] id in
            Task { await self?.unsubscribe(id) }
        }
    }

    private func unsubscribe(_ id: UUID) {
        model.unsubscribe(id)
    }
}
