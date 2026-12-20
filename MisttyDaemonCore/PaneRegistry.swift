import Foundation
import MisttyShared

package final class PaneRegistry {
    package enum Event: Sendable {
        case exited(status: Int32, wait: Bool)
        case dismissed
        case effects
    }

    private let epoch: UUID
    private let handshake: Handshake?
    private let clipboard: ClipboardBroker?
    private let notify: @Sendable (PaneIdentity, Event) -> Void
    private(set) var configRevision: UInt64 = 0
    let closing = DispatchGroup()
    private var policy: TerminalPolicy
    private var workers: [PaneIdentity: PaneWorker] = [:]

    package init(epoch: UUID, handshake: Handshake? = nil, clipboard: ClipboardBroker? = nil,
                 policy: TerminalPolicy = TerminalPolicy(),
                 notify: @escaping @Sendable (PaneIdentity, Event) -> Void) {
        self.policy = policy
        self.epoch = epoch
        self.handshake = handshake
        self.clipboard = clipboard
        self.notify = notify
    }

    var count: Int { workers.count }

    package func worker(_ pane: PaneIdentity) -> PaneWorker? { workers[pane] }

    func reloadConfig(_ policy: TerminalPolicy) {
        guard self.policy != policy else { return }
        let needsSnapshot = self.policy.colors != policy.colors
            || self.policy.scrollbackBytes != policy.scrollbackBytes
            || self.policy.scrollbackLines != policy.scrollbackLines
        self.policy = policy
        if needsSnapshot { configRevision += 1 }
        for worker in workers.values { worker.reload(configRevision, policy: policy) }
    }

    package func start(_ pane: PaneIdentity, settings: LaunchSettings, suspended: Bool = false) throws {
        guard workers[pane] == nil else { throw WorkspaceError.invalidOperation }
        let wait = settings.waitAfterCommand
        let dismiss: @Sendable () -> Void = { [notify] in notify(pane, .dismissed) }
        let worker = try PaneWorker(argv: settings.argv, cwd: settings.cwd,
                                    env: settings.environment, size: settings.size,
                                    epoch: epoch, identity: pane,
                                    handshake: handshake, clipboard: clipboard,
                                    initialBytes: settings.initialBytes, suspended: suspended,
                                    configRevision: configRevision,
                                    policy: policy, onEffects: { [notify] in notify(pane, .effects) },
                                    onDismiss: wait ? dismiss : nil) {
            [notify] status in notify(pane, .exited(status: status, wait: wait))
        }
        workers[pane] = worker
    }

    package func close(_ pane: PaneIdentity) {
        clipboard?.bind(pane, session: nil)
        workers.removeValue(forKey: pane)?.close(in: closing)
    }

    func close(_ panes: some Sequence<PaneIdentity>) {
        for pane in panes { close(pane) }
    }

    package func reconcile(from old: WorkspaceState, to next: WorkspaceState,
                           command: WorkspaceCommand?, bundleURL: URL, launcher: JobLauncher,
                           restoring: [Int: String] = [:], commit: () throws -> Void) throws {
        let existing = Set(old.panes.map(\.identity))
        let removed = existing.subtracting(next.panes.map(\.identity))
        var started: [PaneIdentity] = []
        do {
            for session in next.sessions {
                for pane in session.tabs.flatMap(\.panes) where !existing.contains(pane.identity) {
                    let (exec, mode) = command?.launch(in: session) ?? (nil, .command)
                    #if DEBUG
                    if command == nil, pane.id == 2, let root = DaemonMode.fixtureRoot, root == launcher.home.path,
                       unlink(root + "/delay-second-launch") == 0 { usleep(500_000) }
                    #endif
                    let resume = restoring[pane.id]
                    let request = LaunchRequest(pane: pane.identity, directory: pane.currentWorkingDirectory ?? pane.directory,
                                                command: resume ?? exec, mode: resume == nil ? mode : .shell,
                                                bundleURL: bundleURL, lastSize: pane.size)
                    started.append(pane.identity)
                    clipboard?.bind(pane.identity, session: session.id)
                    try start(pane.identity, settings: launcher.prepare(request), suspended: true)
                }
                for popup in session.popups where !existing.contains(popup.pane.identity) {
                    let pane = popup.pane
                    let request = LaunchRequest(pane: pane.identity, directory: pane.directory,
                                                command: popup.definition.launchCommand,
                                                waitAfterCommand: !popup.definition.closeOnExit,
                                                bundleURL: bundleURL, lastSize: pane.size)
                    started.append(pane.identity)
                    clipboard?.bind(pane.identity, session: session.id)
                    try start(pane.identity, settings: launcher.prepare(request), suspended: true)
                }
            }
            try commit()
            for pane in started { workers[pane]?.resume() }
        } catch {
            started.forEach(close)
            throw error
        }
        close(removed)
        for session in next.sessions {
            for pane in session.tabs.flatMap(\.panes) where existing.contains(pane.identity) {
                clipboard?.bind(pane.identity, session: session.id)
            }
        }
        for session in old.sessions where !next.sessions.contains(where: { $0.id == session.id }) {
            clipboard?.close(session: session.id)
        }
    }
}

private extension WorkspaceCommand {
    func launch(in session: WorkspaceSession) -> (String?, LaunchRequest.InputMode) {
        switch self {
        case let .createSession(_, _, _, _, exec, ssh):
            return (exec ?? ssh, ssh != nil && (exec == nil || exec == ssh) ? .exec : .command)
        case let .createTab(_, _, exec):
            return (exec, exec != nil && exec == session.sshCommand ? .exec : .command)
        case .split(_, _, true):
            return (session.sshCommand, .exec)
        default:
            return (nil, .command)
        }
    }
}
