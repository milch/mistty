import Darwin
import Foundation
import MisttyShared

final class AgentMonitor {
    private final class Registration {
        var launch: AgentLaunch
        let name: String
        let manual: Bool
        let source: DispatchSourceProcess

        init(_ launch: AgentLaunch, name: String, manual: Bool,
             exited: @escaping @Sendable (AgentLaunch) -> Void) {
            self.launch = launch
            self.name = name
            self.manual = manual
            source = DispatchSource.makeProcessSource(identifier: launch.pid, eventMask: .exit, queue: .global())
            source.setEventHandler { exited(launch) }
            source.activate()
        }

        deinit { source.cancel() }
    }

    #if DEBUG
    private var acceptedReports = 0
    #endif
    private let model: WorkspaceModel
    private let exited: @Sendable (AgentLaunch) -> Void
    var pending: Set<PaneIdentity> = []
    private var registrations: [PaneIdentity: Registration] = [:]
    private let handshake: Handshake
    private var focus: (pane: PaneIdentity, attachment: UUID, stream: PaneSubscription?)?

    init(model: WorkspaceModel, handshake: Handshake, exited: @escaping @Sendable (AgentLaunch) -> Void) {
        self.model = model
        self.handshake = handshake
        self.exited = exited
    }

    func focus(_ pane: PaneIdentity?, attachment: UUID, stream: PaneSubscription? = nil) {
        focus = pane.map { ($0, attachment, stream) }
    }

    private func viewed(_ pane: PaneIdentity, attachment: UUID?) -> Bool {
        guard let focus, focus.pane == pane, focus.attachment == attachment,
              attachment == handshake.currentAttachment else { return false }
        return focus.stream == nil || focus.stream?.readyCursor?.pane == pane
    }

    func record(_ event: AttentionEvent, pane: PaneIdentity) {
        record(event, pane: pane, attachment: handshake.currentAttachment)
    }

    private func record(_ event: AttentionEvent, pane: PaneIdentity, attachment: UUID?) {
        let live = attachment != nil && attachment == handshake.currentAttachment
        let viewed = viewed(pane, attachment: attachment)
        guard let current = model.state.panes.first(where: { $0.identity == pane }) else { return }
        var attention = current.attention
        attention.apply(event, viewed: viewed, sequence: model.revision + 1)
        var banner = false
        if case .osc = event { banner = live && !viewed }
        publish(attention, current: current, banner: banner)
    }

    private func publish(_ attention: PaneAttention, current: WorkspacePane, banner: Bool = false) {
        let pane = current.identity
        var session: AgentSessionSnapshot?
        if pending.contains(pane), let saved = current.agentSession {
            session = AgentSessionSnapshot(agent: saved.agent, sessionID: saved.sessionID,
                completion: attention.status == .done ? (attention.agentUnread ? .unread : .reviewed) : nil)
        } else if let agent = registrations[pane], let id = agent.launch.sessionID {
            let snapshot = AgentSessionSnapshot(
                agent: agent.name, sessionID: id,
                completion: attention.status == .done ? (attention.agentUnread ? .unread : .reviewed) : nil)
            if snapshot.resumeCommand != nil { session = snapshot }
        }
        guard attention != current.attention || session != current.agentSession else { return }
        _ = try? model.update(pane, .attention(attention, session), banner: banner)
    }

    func foregroundAgent(_ worker: PaneWorker) -> String? {
        guard let current = registrations[worker.identity], current.launch.isAlive else { return nil }
        let group = worker.foregroundGroup()
        guard group > 0, getpgid(current.launch.pid) == group else { return nil }
        return current.name
    }

    func restorableSession(_ pane: WorkspacePane, worker: PaneWorker?) -> AgentSessionSnapshot? {
        guard let session = pane.agentSession, let worker, worker.identity == pane.identity else { return nil }
        guard let current = registrations[pane.identity] else {
            return pending.contains(pane.identity) ? session : nil
        }
        guard !current.manual, foregroundAgent(worker) != nil,
              pending.contains(pane.identity) || session.sessionID == current.launch.sessionID else { return nil }
        return session
    }

    func review(_ pane: PaneIdentity, through sequence: UInt64) {
        guard let current = model.state.panes.first(where: { $0.identity == pane }) else { return }
        guard current.attention.sequence == sequence else { return }
        if current.bellSequence != nil { _ = try? model.update(pane, .bell(nil)) }
        if current.attention.unread { record(.review, pane: pane) }
    }

    func apply(_ worker: PaneWorker, notificationsEnabled: Bool) {
        let pane = worker.identity
        for item in worker.takeEffects() {
            switch item.effect {
            case .geometry(let grid):
                if model.state.panes.first(where: { $0.identity == pane })?.size != grid {
                    _ = try? model.update(pane, .geometry(grid))
                }
            case .bell:
                if !viewed(pane, attachment: item.attachment) {
                    _ = try? model.update(pane, .bell(model.revision + 1))
                }
            case .title(let value):
                guard let title = TerminalTitle.sanitized(value),
                      let current = model.state.panes.first(where: { $0.identity == pane }),
                      current.processTitle != title else { continue }
                var remote: Bool?
                if TerminalTitle.isNeovim(title), !TerminalTitle.isNeovim(current.processTitle) {
                    let process = ForegroundProcessResolver.current(foregroundPgid: worker.foregroundGroup())
                    remote = process.map { ForegroundProcessResolver.remoteShellExecutables.contains($0.executable) }
                }
                _ = try? model.update(pane, .title(title, remoteShell: remote))
            case .pwd(let value):
                let directory: URL?
                if value.isEmpty {
                    directory = nil
                } else if value.hasPrefix("/") {
                    directory = URL(filePath: value, directoryHint: .isDirectory)
                } else if let url = URL(string: value), url.isFileURL, url.path.hasPrefix("/"),
                          ["", "localhost", ProcessInfo.processInfo.hostName].contains(url.host ?? "") {
                    directory = URL(filePath: url.path, directoryHint: .isDirectory)
                } else { continue }
                if model.state.panes.first(where: { $0.identity == pane })?.currentWorkingDirectory != directory {
                    _ = try? model.update(pane, .directory(directory))
                }
            case .progress(let progress):
                if model.state.panes.first(where: { $0.identity == pane })?.progress != progress {
                    _ = try? model.update(pane, .progress(progress))
                }
            case let .notification(raw, body):
                guard notificationsEnabled,
                      let current = model.state.panes.first(where: { $0.identity == pane }) else { continue }
                let session = model.state.sessions.first { session in
                    session.tabs.contains { $0.panes.contains { $0.identity == pane } } ||
                        session.popups.contains { $0.pane.identity == pane }
                }
                let label = session?.customName ?? session?.activeTab?.activePane?.directory.lastPathComponent
                    ?? current.directory.lastPathComponent
                let title = resolveNotificationTitle(rawTitle: raw, processTitle: current.processTitle, sessionLabel: label)
                record(.osc(title, body), pane: pane, attachment: item.attachment)
            }
        }
    }

    func expire(_ pane: PaneIdentity) {
        if registrations[pane] == nil, pending.remove(pane) != nil { record(.exit, pane: pane) }
    }

    func remove(_ pane: PaneIdentity, closing: Bool = false) {
        if closing, focus?.pane == pane { focus = nil }
        let wasPending = pending.remove(pane) != nil
        if registrations.removeValue(forKey: pane) != nil || wasPending, !closing {
            record(.exit, pane: pane)
        }
    }

    func leaderExited(_ launch: AgentLaunch, worker: PaneWorker) {
        guard let current = registrations[worker.identity],
              current.launch.accepts(launch.identity, generation: launch.generation) else { return }
        if current.manual, worker.foregroundGroup() == launch.pid,
           kill(-launch.pid, 0) == 0 || errno == EPERM {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { [exited] in
                exited(launch)
            }
            return
        }
        remove(worker.identity)
    }

    private func register(_ worker: PaneWorker, pid: pid_t, name: String, manual: Bool) throws -> UUID {
        let pane = worker.identity
        let launch = AgentLaunch(identity: pane, generation: UUID(), pid: pid)
        let group = worker.foregroundGroup()
        guard pid > 0, group > 0, manual ? group == pid : getpgid(pid) == group else {
            throw MisttyIPC.error(.invalidArgument, "Agent PID is outside the pane's foreground job")
        }
        let registration = Registration(launch, name: name, manual: manual, exited: exited)
        let alive = launch.isAlive
        guard alive || (manual && (kill(-group, 0) == 0 || errno == EPERM)) else {
            throw MisttyIPC.error(.invalidArgument, "Cannot register agent launch")
        }
        let resuming = !manual && registrations[pane] == nil && pending.contains(pane) &&
            model.state.panes.first(where: { $0.identity == pane })?.agentSession?.agent == name
        registrations[pane] = registration
        if !resuming {
            pending.remove(pane)
            record(.exit, pane: pane)
        }
        if !alive { leaderExited(launch, worker: worker) }
        return launch.generation
    }

    func handle(_ request: CLIRequest, worker: PaneWorker) throws -> [String: String]? {
        let pane = worker.identity
        let status = request.string("status").flatMap(AgentStatus.init(rawValue:))
        switch request.method {
        case "registerAgent":
            guard request.params["generation"] == nil,
                  let pid = request.integer("pid").flatMap(pid_t.init(exactly:)), pid > 0,
                  let name = request.string("agent")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                throw MisttyIPC.error(.invalidArgument, "Expected a positive pid and agent name")
            }
            let generation = try register(worker, pid: pid, name: name, manual: false)
            return ["generation": generation.uuidString]
        case "setPaneStatus":
            guard let status else { throw MisttyIPC.error(.invalidArgument, "Invalid agent status") }
            let group = worker.foregroundGroup()
            guard group > 0 else { throw MisttyIPC.error(.invalidArgument, "Pane has no foreground job") }
            let current = registrations[pane]
            if let current, !current.manual, current.launch.isAlive {
                throw MisttyIPC.error(.invalidArgument, "Pane has a live registered agent")
            }
            if current?.manual != true || current?.launch.pid != group {
                _ = try register(worker, pid: group, name: "manual", manual: true)
            }
            record(.agent("manual", status), pane: pane)
        default:
            guard let generation = request.string("generation").flatMap(UUID.init(uuidString:)),
                  let current = registrations[pane], !current.manual,
                  current.launch.accepts(pane, generation: generation) else {
                throw MisttyIPC.error(.invalidArgument, "Agent launch is stale")
            }
            guard current.launch.isAlive else {
                remove(pane)
                throw MisttyIPC.error(.invalidArgument, "Agent launch has exited")
            }
            let group = worker.foregroundGroup()
            guard group > 0, getpgid(current.launch.pid) == group else {
                throw MisttyIPC.error(.invalidArgument, "Agent PID is outside the pane's foreground job")
            }
            let starting = request.method == "reportAgent" && request.string("hook") == "SessionStart" && status == .idle
            let session = request.string("sessionID")
            guard request.method == "endAgent" || status != nil,
                  request.params["sessionID"] == nil || session?.isEmpty == false,
                  current.launch.bindSession(session, starting: starting && current.name == "claude") else {
                throw MisttyIPC.error(.invalidArgument, "Invalid agent status or stale session")
            }
            if pending.remove(pane) != nil,
               model.state.panes.first(where: { $0.identity == pane })?.agentSession?.sessionID != session {
                record(.exit, pane: pane)
            }
            if request.method == "endAgent" {
                if request.string("hook") == "SessionEnd", session != nil, current.name == "claude" {
                    current.launch.endSession()
                    record(.exit, pane: pane)
                } else {
                    remove(pane)
                }
            } else if let status {
                #if DEBUG
                if let root = DaemonMode.fixtureRoot {
                    acceptedReports += 1
                    try Data(String(acceptedReports).utf8).write(
                        to: URL(filePath: root + "/accepted-agent-reports"), options: .atomic)
                }
                #endif
                let unsupported = session != nil && current.name == "claude" && status == .needsInput
                    && !current.launch.supportsClaudePermissionRecovery
                if let value = model.state.panes.first(where: { $0.identity == pane }),
                   unsupported || (starting && value.attention.status == .done) {
                    publish(value.attention, current: value)
                } else {
                    record(.agent(current.name, status), pane: pane)
                }
            }
        }
        return nil
    }
}

extension WorkspaceService {
    func agentExited(_ launch: AgentLaunch) {
        guard let worker = worker(launch.identity) else { return }
        agents.leaderExited(launch, worker: worker)
    }

    package func focus(_ pane: PaneIdentity?, attachment: UUID, stream: PaneSubscription? = nil) {
        guard handshake.currentAttachment == attachment else { return }
        if let pane, worker(pane) == nil { return }
        if let old = terminalFocus, old.pane != pane || old.attachment != attachment || old.stream !== stream {
            worker(old.pane)?.focus(false, attachment: old.attachment)
        }
        if let pane { worker(pane)?.focus(true, attachment: attachment, stream: stream) }
        terminalFocus = pane.map { ($0, attachment, stream) }
        agents.focus(pane, attachment: attachment, stream: stream)
    }

    func focusVisible(_ pane: PaneIdentity?, through sequence: UInt64, panes: PaneMultiplexer) {
        guard self.panes === panes, handshake.currentAttachment == panes.attachment else { return }
        guard let pane else { focus(nil, attachment: panes.attachment); return }
        guard let stream = panes.subscription(pane),
              stream.watchFocus({ [weak self] in await self?.lostFocus($0) }) else { return }
        focus(pane, attachment: panes.attachment, stream: stream)
        if stream.readyCursor != nil { review(pane, through: sequence, attachment: panes.attachment) }
    }

    private func lostFocus(_ stream: PaneSubscription) {
        guard let old = terminalFocus, old.stream === stream else { return }
        focus(nil, attachment: old.attachment)
    }

    func hidden(_ pane: PaneIdentity, attachment: UUID) {
        if terminalFocus?.pane == pane { focus(nil, attachment: attachment) }
    }

    package func detached(_ attachment: UUID) {
        if panes?.attachment == attachment { panes = nil }
        guard let old = terminalFocus, old.attachment == attachment else { return }
        worker(old.pane)?.focus(false, attachment: attachment)
        terminalFocus = nil
        agents.focus(nil, attachment: attachment)
    }

    package func review(_ pane: PaneIdentity, through sequence: UInt64, attachment: UUID) {
        guard handshake.currentAttachment == attachment else { return }
        agents.review(pane, through: sequence)
    }
}
