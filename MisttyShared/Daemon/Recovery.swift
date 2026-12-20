import Foundation

package enum OwnerState: Sendable { case live, missing, uncertain }
package enum CheckpointState: Sendable { case absent, empty, populated, invalid }
package enum StartIntent: String, Sendable { case GUI, CLI, restore, fresh }
package enum StartDecision: String, Sendable {
    case attach, initialize, `import`, choose, recoveryRequired, restore, fresh, refuse
}

package enum Recovery {
    package static func decide(owner: OwnerState, checkpoint: CheckpointState, intent: StartIntent) -> StartDecision {
        switch owner {
        case .live: return .attach
        case .uncertain: return .refuse
        case .missing: break
        }
        switch checkpoint {
        case .invalid: return .refuse
        case .empty: return .initialize
        case .absent: return intent == .GUI ? .import : .initialize
        case .populated:
            switch intent {
            case .GUI: return .choose
            case .CLI: return .recoveryRequired
            case .restore: return .restore
            case .fresh: return .fresh
            }
        }
    }
}

extension WorkspaceSnapshot {
    package func commands(using config: RestoreConfig) -> [Int: String] {
        windows.reduce(into: [:]) { $0.merge($1.commands(using: config)) { old, _ in old } }
    }
}

extension WindowSnapshot {
    package func commands(using config: RestoreConfig) -> [Int: String] {
        var commands: [Int: String] = [:]
        func visit(_ layout: LayoutNodeSnapshot) {
            switch layout {
            case let .leaf(pane): commands[pane.id] = config.command(for: pane)
            case let .split(_, a, b, _):
                visit(a)
                visit(b)
            }
        }
        for tab in sessions.flatMap(\.tabs) { visit(tab.layout) }
        return commands
    }
}

extension WorkspaceWindow {
    init(snapshot: WindowSnapshot, home: URL, sequence: UInt64) {
        self.init(id: snapshot.id, sidebarVisible: true)
        sessions = snapshot.sessions.map { session in
            let directory = RestoreConfig.resolveCWD(session.directory, home: home) ?? home
            var value = WorkspaceSession(id: session.id, name: session.name, customName: session.customName,
                                         directory: directory, sshCommand: session.sshCommand,
                                         lastActivatedAt: session.lastActivatedAt)
            value.tabs = session.tabs.map {
                WorkspaceTab(snapshot: $0, directory: directory, home: home, sequence: sequence)
            }
            value.activeTabID = session.activeTabID
            if value.activeTab == nil { value.activeTabID = value.tabs.first?.id }
            return value
        }
        activeSessionID = snapshot.activeSessionID
        if activeSession == nil { activeSessionID = sessions.first?.id }
    }
}

private extension WorkspaceTab {
    init(snapshot: TabSnapshot, directory: URL, home: URL, sequence: UInt64) {
        let tabDirectory = RestoreConfig.resolveCWD(snapshot.directory, home: home) ?? directory
        var panes = [WorkspacePane]()
        func restore(_ layout: LayoutNodeSnapshot) -> PaneLayoutNode {
            switch layout {
            case .leaf(let saved):
                var pane = WorkspacePane(identity: PaneIdentity(id: saved.id),
                    directory: RestoreConfig.resolveCWD(saved.directory, home: home) ?? tabDirectory,
                    currentWorkingDirectory: RestoreConfig.resolveCWD(saved.currentWorkingDirectory, home: home))
                if let agent = saved.agentSession, agent.resumeCommand != nil {
                    pane.agentSession = agent
                    if let completion = agent.completion {
                        pane.attention.apply(.agent(agent.agent, .done), viewed: completion == .reviewed,
                                             sequence: sequence)
                    }
                }
                panes.append(pane)
                return .leaf(saved.id)
            case let .split(axis, a, b, ratio):
                return .split(axis == .horizontal ? .horizontal : .vertical, restore(a), restore(b), ratio)
            }
        }
        let root = restore(snapshot.layout)
        self.init(id: snapshot.id, pane: panes[0], title: snapshot.customTitle, directory: tabDirectory)
        self.panes = panes
        layout = SplitTree(root: root)
        if let id = snapshot.activePaneID, panes.contains(where: { $0.id == id }) { activePaneID = id }
    }
}

extension WorkspaceState {
    package func snapshot(capture: (WorkspacePane) -> PaneSnapshot) throws -> WorkspaceSnapshot {
        let snapshots = try windows.map { try $0.snapshot(capture: capture) }
        return WorkspaceSnapshot(version: WorkspaceSnapshot.currentVersion, windows: snapshots,
                                 activeWindowID: activeWindowID)
    }
}

extension WorkspaceWindow {
    func snapshot(capture: (WorkspacePane) -> PaneSnapshot) throws -> WindowSnapshot {
        let sessions = try self.sessions.map { session in
            let tabs = try session.tabs.map { tab in
                let panes = Dictionary(uniqueKeysWithValues: tab.panes.map { pane in
                    (pane.id, capture(pane))
                })
                return try TabSnapshot(id: tab.id, customTitle: tab.customTitle, directory: tab.directory,
                                       layout: tab.layout.root.snapshot(panes), activePaneID: tab.activePaneID)
            }
            return SessionSnapshot(id: session.id, name: session.name, customName: session.customName,
                                   directory: session.directory, sshCommand: session.sshCommand,
                                   lastActivatedAt: session.lastActivatedAt, tabs: tabs,
                                   activeTabID: session.activeTabID)
        }
        return WindowSnapshot(id: id, sessions: sessions, activeSessionID: activeSessionID)
    }
}

private extension PaneLayoutNode {
    func snapshot(_ panes: [Int: PaneSnapshot]) throws -> LayoutNodeSnapshot {
        switch self {
        case .empty: throw WorkspaceError.invalidOperation
        case let .leaf(id):
            guard let pane = panes[id] else { throw WorkspaceError.notFound }
            return .leaf(pane: pane)
        case let .split(axis, a, b, ratio):
            return try .split(direction: axis == .horizontal ? .horizontal : .vertical,
                              a: a.snapshot(panes), b: b.snapshot(panes), ratio: ratio)
        }
    }
}
