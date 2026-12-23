import Foundation

package enum WorkspacePaneUpdate: Sendable {
    case title(String?, remoteShell: Bool? = nil)
    case foreground(remoteShell: Bool, scrollAgent: Bool)
    case directory(URL?)
    case geometry(GridSize)
    case exited(Int32)
    case attention(PaneAttention, AgentSessionSnapshot?)
    case bell(UInt64?)
    case progress(TerminalProgress?)

    fileprivate func apply(to pane: inout WorkspacePane) throws {
        switch self {
        case let .attention(attention, session):
            pane.attention = attention
            pane.agentSession = session
        case let .bell(sequence):
            pane.bellSequence = sequence
            if let sequence { pane.attention.recordBell(sequence: sequence) }
        case let .progress(progress): pane.progress = progress
        case let .title(title, remote):
            pane.processTitle = title
            if let remote { pane.remoteShell = remote }
        case let .foreground(remote, scrollAgent):
            pane.remoteShell = remote
            pane.foregroundScrollAgent = scrollAgent
        case let .directory(directory): pane.currentWorkingDirectory = directory
        case let .exited(status): pane.exitStatus = status
        case let .geometry(size):
            guard size.columns > 0, size.rows > 0 else { throw WorkspaceError.invalidOperation }
            pane.size = size
        }
    }
}

package final class WorkspaceModel {
    private var workspace = WorkspaceDraft()
    private var listeners: [UUID: AsyncStream<WorkspaceChange>.Continuation] = [:]
    package private(set) var commandRevision: UInt64 = 0
    package private(set) var endAllRevision: UInt64 = 0
    package private(set) var revision: UInt64 = 0
    package var state: WorkspaceState { workspace.state }

    private let home: URL
    package var recentlyClosed: WindowSnapshot? { workspace.closed.last }

    package init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    package func restore(_ snapshot: WorkspaceSnapshot, prepare: (WorkspaceState) throws -> Void) throws {
        guard revision == 0 else { throw WorkspaceError.invalidOperation }
        try snapshot.validate()
        var next = WorkspaceDraft()
        next.state.windows = snapshot.windows.map { WorkspaceWindow(snapshot: $0, home: home, sequence: 1) }
        next.state.activeWindowID = snapshot.activeWindowID
        if next.state.activeWindow == nil { next.state.activeWindowID = next.state.windows.first?.id }
        next.nextWindow = (next.state.windows.map(\.id).max() ?? 0) + 1
        next.nextSession = (next.state.sessions.map(\.id).max() ?? 0) + 1
        next.nextTab = (next.state.tabs.map(\.id).max() ?? 0) + 1
        next.nextPane = (next.state.panes.map(\.id).max() ?? 0) + 1
        try prepare(next.state)
        commandRevision = publish(next, id: nil).revision
        endAllRevision = commandRevision
    }

    deinit {
        for listener in listeners.values { listener.finish() }
    }

    package func subscribe(
        onTermination: @escaping @Sendable (UUID) -> Void = { _ in }
    ) -> AsyncStream<WorkspaceChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<WorkspaceChange>.makeStream(
            bufferingPolicy: .bufferingOldest(32))
        continuation.onTermination = { _ in onTermination(id) }
        listeners[id] = continuation
        continuation.yield(WorkspaceChange(revision: revision, commandID: nil, state: state))
        return stream
    }

    package func unsubscribe(_ id: UUID) {
        listeners.removeValue(forKey: id)?.finish()
    }

    private func snapshot(_ pane: WorkspacePane) -> PaneSnapshot {
        PaneSnapshot(id: pane.id, directory: pane.directory, currentWorkingDirectory: pane.currentWorkingDirectory)
    }

    @discardableResult
    package func execute(
        _ request: WorkspaceRequest,
        prepare: (WorkspaceState, WorkspaceState) throws -> Void = { _, _ in }
    ) throws -> WorkspaceChange {
        try execute(request, capture: snapshot, prepare: prepare)
    }

    @discardableResult
    package func generated(
        _ command: WorkspaceCommand,
        prepare: (WorkspaceState, WorkspaceState) throws -> Void = { _, _ in }
    ) throws -> WorkspaceChange {
        try generated(command, capture: snapshot, prepare: prepare)
    }

    @discardableResult
    package func execute(
        _ request: WorkspaceRequest,
        capture: (WorkspacePane) -> PaneSnapshot,
        prepare: (WorkspaceState, WorkspaceState) throws -> Void = { _, _ in }
    ) throws -> WorkspaceChange {
        guard request.baseRevision == revision else {
            throw WorkspaceError.staleRevision(current: revision)
        }
        return try commit(request.command, id: request.id, capture: capture, prepare: prepare)
    }

    @discardableResult
    package func generated(
        _ command: WorkspaceCommand,
        capture: (WorkspacePane) -> PaneSnapshot,
        prepare: (WorkspaceState, WorkspaceState) throws -> Void = { _, _ in }
    ) throws -> WorkspaceChange {
        try commit(command, id: nil, capture: capture, prepare: prepare)
    }

    private func commit(
        _ command: WorkspaceCommand, id: UUID?,
        capture: (WorkspacePane) -> PaneSnapshot,
        prepare: (WorkspaceState, WorkspaceState) throws -> Void
    ) throws -> WorkspaceChange {
        var next = workspace
        try next.apply(command, capture: capture, home: home, sequence: revision + 1)
        try prepare(state, next.state)
        if Set(state.windows.map(\.id)) != Set(next.state.windows.map(\.id)) ||
            Set(state.panes.map(\.identity)) != Set(next.state.panes.map(\.identity)) {
            endAllRevision = revision + 1
        }
        let change = publish(next, id: id)
        commandRevision = change.revision
        return change
    }

    @discardableResult
    package func update(_ pane: PaneIdentity, _ event: WorkspacePaneUpdate,
                        banner: Bool = false) throws -> WorkspaceChange {
        var next = workspace
        try next.update(pane, event)
        return publish(next, id: nil, liveBanner: banner ? pane : nil)
    }

    private func publish(_ next: WorkspaceDraft, id: UUID?, liveBanner: PaneIdentity? = nil) -> WorkspaceChange {
        workspace = next
        revision += 1
        let change = WorkspaceChange(revision: revision, commandID: id, state: state, liveBanner: liveBanner)
        for (id, listener) in listeners {
            if case .enqueued = listener.yield(change) { continue }
            unsubscribe(id)
        }
        return change
    }
}

private struct WorkspaceDraft {
    var state = WorkspaceState()
    var closed: [WindowSnapshot] = []
    var nextWindow = 1
    var nextSession = 1
    var nextTab = 1
    var nextPane = 1
    var nextPopup = 1

    private struct SessionIndex {
        let w: Int
        let s: Int
    }

    private struct TabIndex {
        let session: SessionIndex
        let t: Int
    }

    private subscript(_ index: SessionIndex) -> WorkspaceSession {
        get { state.windows[index.w].sessions[index.s] }
        set { state.windows[index.w].sessions[index.s] = newValue }
    }

    private subscript(_ index: TabIndex) -> WorkspaceTab {
        get { self[index.session].tabs[index.t] }
        set { self[index.session].tabs[index.t] = newValue }
    }

    private func window(_ id: Int) throws -> Int {
        guard let index = state.windows.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceError.notFound
        }
        return index
    }

    private func session(where matches: (WorkspaceSession) -> Bool) throws -> SessionIndex {
        for (w, window) in state.windows.enumerated() {
            if let s = window.sessions.firstIndex(where: matches) { return SessionIndex(w: w, s: s) }
        }
        throw WorkspaceError.notFound
    }

    private func session(_ id: Int) throws -> SessionIndex {
        try session { $0.id == id }
    }

    private func tab(where matches: (WorkspaceTab) -> Bool) throws -> TabIndex {
        for (w, window) in state.windows.enumerated() {
            for (s, session) in window.sessions.enumerated() {
                if let t = session.tabs.firstIndex(where: matches) {
                    return TabIndex(session: SessionIndex(w: w, s: s), t: t)
                }
            }
        }
        throw WorkspaceError.notFound
    }

    private func tab(_ id: Int) throws -> TabIndex {
        try tab { $0.id == id }
    }

    private func owner(of pane: PaneIdentity) throws -> TabIndex {
        guard let index = try? tab(where: { $0.panes.contains { $0.identity == pane } }) else {
            throw WorkspaceError.stalePane
        }
        return index
    }

    mutating func update(_ pane: PaneIdentity, _ event: WorkspacePaneUpdate) throws {
        if let i = try? owner(of: pane), let p = self[i].panes.firstIndex(where: { $0.identity == pane }) {
            try event.apply(to: &self[i].panes[p])
        } else if let s = try? session(where: { $0.popups.contains { $0.pane.identity == pane } }),
                  let p = self[s].popups.firstIndex(where: { $0.pane.identity == pane }) {
            try event.apply(to: &self[s].popups[p].pane)
        } else {
            throw WorkspaceError.stalePane
        }
    }

    mutating func apply(_ command: WorkspaceCommand, capture: (WorkspacePane) -> PaneSnapshot,
                        home: URL, sequence: UInt64) throws {
        switch command {
        case let .createWindow(sidebar):
            state.windows.append(WorkspaceWindow(id: nextWindow, sidebarVisible: sidebar))
            state.activeWindowID = nextWindow
            nextWindow += 1
        case let .focusWindow(id):
            state.activeWindowID = state.windows[try window(id)].id
        case let .setSidebar(id, visible):
            state.windows[try window(id)].sidebarVisible = visible
        case let .closeWindow(id):
            let closedWindow = state.windows.remove(at: try window(id))
            if state.activeWindowID == id { state.activeWindowID = state.windows.last?.id }
            if !closedWindow.sessions.isEmpty {
                closed.append(try closedWindow.snapshot(capture: capture))
                if closed.count > 10 { closed.removeFirst() }
                state.canReopenWindow = true
            }
        case .reopenWindow:
            try reopenWindow(home: home, sequence: sequence)

        case let .createSession(id, name, directory, customName, _, ssh):
            let w = try window(id)
            var session = WorkspaceSession(id: nextSession, name: name, customName: customName,
                                           directory: directory, sshCommand: ssh)
            session.add(newTab(directory: directory))
            state.windows[w].sessions.append(session)
            state.windows[w].activeSessionID = session.id
            nextSession += 1
        case let .renameSession(id, name):
            self[try session(id)].customName = name
        case let .reparentSession(id, directory):
            self[try session(id)].reparent(directory)
        case let .selectSession(id):
            select(try session(id))
        case let .cycleSession(id, forward):
            let w = state.windows[try window(id)]
            select(try session(w.sessions.neighbor(of: w.activeSessionID, forward: forward)))
        case let .reorderSessions(id, ids):
            let w = try window(id)
            try state.windows[w].sessions.reorder(ids)
        case let .closeSession(id):
            closeSession(try session(id))

        case let .createTab(id, title, _):
            let s = try session(id)
            let new = newTab(directory: self[s].directory, title: title)
            self[s].add(new)
        case let .renameTab(id, title):
            self[try tab(id)].customTitle = title
        case let .selectTab(id):
            select(try tab(id))
        case let .cycleTab(id, forward):
            let s = self[try session(id)]
            select(try tab(s.tabs.neighbor(of: s.activeTabID, forward: forward)))
        case let .reorderTabs(id, ids):
            try self[session(id)].tabs.reorder(ids)
        case let .closeTab(id):
            closeTab(try tab(id))

        case let .split(pane, direction, inheritSSH):
            let i = try owner(of: pane)
            let session = self[i.session]
            let source = self[i].panes.first { $0.identity == pane }
            let directory = inheritSSH && session.sshCommand != nil
                ? session.directory : source?.currentWorkingDirectory ?? source?.directory ?? self[i].directory
            var new = newPane(directory: directory)
            if let source { new.size = source.size }
            self[i].insert(new, beside: pane.id, direction: direction)
        case let .movePane(pane, destination, direction):
            try move(pane, to: destination, direction: direction)
        case let .breakPane(pane):
            try move(pane, to: nil, direction: .horizontal)
        case let .focusPane(pane):
            let i = try owner(of: pane)
            self[i].focus(pane.id)
            select(i)
        case let .navigate(pane, direction):
            let i = try owner(of: pane)
            guard let target = self[i].layout.adjacentPaneID(from: pane.id, direction: direction) else {
                throw WorkspaceError.invalidOperation
            }
            self[i].focus(target)
            select(i)
        case let .swap(pane, direction):
            let i = try owner(of: pane)
            guard self[i].layout.swapPane(pane.id, direction: direction) != nil else {
                throw WorkspaceError.invalidOperation
            }
            self[i].sortPanes()
        case let .toggleZoom(pane):
            let i = try owner(of: pane)
            self[i].focus(pane.id)
            self[i].zoomedPaneID = self[i].zoomedPaneID == nil ? pane.id : nil
        case let .rotate(pane):
            try self[owner(of: pane)].layout.rotateDirection(containing: pane.id)
        case let .resize(pane, delta, direction):
            guard delta.isFinite else { throw WorkspaceError.invalidOperation }
            try self[owner(of: pane)].layout.resizeSplit(containing: pane.id, delta: delta, along: direction)
        case let .resizeCells(pane, cells, direction):
            let i = try owner(of: pane)
            guard let size = self[i].panes.first(where: { $0.identity == pane })?.size,
                  let rect = self[i].layout.unitRect(of: pane.id) else { throw WorkspaceError.stalePane }
            let tabCells = direction == .horizontal
                ? CGFloat(size.columns) / rect.width : CGFloat(size.rows) / rect.height
            self[i].layout.resizeSplit(containing: pane.id, cells: cells, along: direction,
                                       cellSize: 1, tabSize: tabCells)
        case let .resizeDivider(a, b, delta):
            let i = try owner(of: a)
            guard self[i].panes.contains(where: { $0.identity == b }) else { throw WorkspaceError.stalePane }
            guard a != b, delta.isFinite else { throw WorkspaceError.invalidOperation }
            self[i].layout.resizeSplit(between: a.id, and: b.id, delta: delta)
        case let .standardLayout(id, layout):
            let i = try tab(id)
            guard self[i].panes.count >= 2 else { return }
            self[i].zoomedPaneID = nil
            self[i].layout = SplitTree(root: SplitTree.apply(layout, to: self[i].layout.leafIDs))
            self[i].sortPanes()
        case let .closePane(pane):
            let i = try owner(of: pane)
            self[i].remove(pane.id)
            if self[i].panes.isEmpty { closeTab(i) }

        case let .openPopup(id, definition):
            try open(definition, in: session(id), toggle: false)
        case let .togglePopup(id, definition):
            try open(definition, in: session(id), toggle: true)
        case let .hidePopup(id), let .closePopup(id):
            let s = try session { $0.popups.contains { $0.id == id } }
            if self[s].activePopupID == id { self[s].activePopupID = nil }
            if case .closePopup = command { self[s].popups.removeAll { $0.id == id } }
        }
    }

    private mutating func newPane(directory: URL) -> WorkspacePane {
        defer { nextPane += 1 }
        return WorkspacePane(identity: PaneIdentity(id: nextPane), directory: directory)
    }

    private mutating func newTab(directory: URL, title: String? = nil) -> WorkspaceTab {
        defer { nextTab += 1 }
        return WorkspaceTab(id: nextTab, pane: newPane(directory: directory), title: title)
    }

    private mutating func select(_ index: SessionIndex) {
        state.activeWindowID = state.windows[index.w].id
        state.windows[index.w].activeSessionID = self[index].id
        self[index].lastActivatedAt = Date()
    }

    private mutating func select(_ index: TabIndex) {
        select(index.session)
        self[index.session].activeTabID = self[index].id
    }

    private mutating func closeSession(_ index: SessionIndex) {
        let removed = state.windows[index.w].sessions.remove(at: index.s)
        if state.windows[index.w].activeSessionID == removed.id {
            state.windows[index.w].activeSessionID = state.windows[index.w].sessions.last?.id
            if let last = state.windows[index.w].sessions.indices.last {
                state.windows[index.w].sessions[last].lastActivatedAt = Date()
            }
        }
    }

    private mutating func closeTab(_ index: TabIndex) {
        self[index.session].removeTab(at: index.t)
        if self[index.session].tabs.isEmpty { closeSession(index.session) }
    }

    private mutating func move(_ identity: PaneIdentity, to id: Int?, direction: SplitDirection) throws {
        let source = try owner(of: identity)
        let s = source.session
        guard let pane = self[source].panes.first(where: { $0.identity == identity }) else {
            throw WorkspaceError.stalePane
        }
        if let id {
            guard id != self[source].id,
                  let target = self[s].tabs.firstIndex(where: { $0.id == id })
            else { throw WorkspaceError.invalidOperation }
            let active = self[s].tabs[target].activePaneID
            self[s].tabs[target].insert(pane, beside: active, direction: direction)
            self[s].activeTabID = id
        } else {
            guard self[source].panes.count > 1 else { throw WorkspaceError.invalidOperation }
            self[s].add(WorkspaceTab(id: nextTab, pane: pane))
            nextTab += 1
        }
        self[source].remove(identity.id)
        if self[source].panes.isEmpty { self[s].removeTab(at: source.t) }
    }

    private mutating func open(_ definition: PopupDefinition, in index: SessionIndex, toggle: Bool) throws {
        let session = self[index]
        if let existing = session.popups.first(where: { $0.definition.name == definition.name }) {
            self[index].activePopupID = toggle && session.activePopupID == existing.id ? nil : existing.id
            return
        }
        guard definition.width.isFinite, definition.height.isFinite else {
            throw WorkspaceError.invalidOperation
        }
        let directory: URL
        switch definition.cwdSource {
        case .session: directory = session.directory
        case .home: directory = FileManager.default.homeDirectoryForCurrentUser
        case .activePane:
            let pane = session.activeTab?.activePane
            directory = pane?.currentWorkingDirectory ?? pane?.directory ?? session.directory
        }
        let popup = WorkspacePopup(id: nextPopup, definition: definition, pane: newPane(directory: directory))
        self[index].popups.append(popup)
        self[index].activePopupID = nextPopup
        nextPopup += 1
    }

    private mutating func reopenWindow(home: URL, sequence: UInt64) throws {
        guard let snapshot = closed.popLast() else { throw WorkspaceError.notFound }
        var window = WorkspaceWindow(snapshot: snapshot, home: home, sequence: sequence)
        state.canReopenWindow = !closed.isEmpty
        window.id = nextWindow
        nextWindow += 1
        for s in window.sessions.indices {
            window.sessions[s].id = nextSession
            nextSession += 1
        }
        window.activeSessionID = window.sessions.first?.id
        window.sessions[0].lastActivatedAt = Date()
        state.windows.append(window)
        state.activeWindowID = window.id
    }
}

private extension Array where Element: Identifiable, Element.ID == Int {
    func neighbor(of id: Int?, forward: Bool) throws -> Int {
        guard let index = firstIndex(where: { $0.id == id }) else { throw WorkspaceError.notFound }
        return self[(index + (forward ? 1 : count - 1)) % count].id
    }

    mutating func reorder(_ ids: [Int]) throws {
        let byID = Dictionary(uniqueKeysWithValues: map { ($0.id, $0) })
        guard ids.count == count, Set(ids) == Set(byID.keys) else {
            throw WorkspaceError.invalidOperation
        }
        self = ids.compactMap { byID[$0] }
    }
}
