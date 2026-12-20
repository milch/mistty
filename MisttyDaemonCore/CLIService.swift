import Foundation
import MisttyShared

package struct CLIService: Sendable {
    let workspace: WorkspaceService

    package init(workspace: WorkspaceService) {
        self.workspace = workspace
    }

    package func handle(_ request: CLIRequest) async throws -> Data {
        do { return try await workspace.handleCLI(request) }
        catch WorkspaceError.notFound { throw MisttyIPC.error(.entityNotFound, "Target not found") }
        catch WorkspaceError.invalidOperation { throw MisttyIPC.error(.operationFailed, "Operation unavailable") }
        catch is WorkspaceError { throw MisttyIPC.error(.invalidArgument, "Stale workspace target") }
        catch let error as NSError where error.domain == MisttyIPC.errorDomain { throw error }
        catch { throw MisttyIPC.error(.operationFailed, "Daemon operation failed") }
    }
}

private extension CLIRequest {
    func id(_ key: String = "id", defaultActive: Bool = false) throws -> Int {
        if defaultActive, params[key] == nil { return 0 }
        guard let id = integer(key), id >= 0 else {
            throw MisttyIPC.error(.invalidArgument, "Invalid \(key)")
        }
        return id
    }

    func required(_ key: String) throws -> String {
        guard let value = string(key) else { throw MisttyIPC.error(.invalidArgument, "Expected \(key)") }
        return value
    }

    func direction() throws -> NavigationDirection {
        guard let direction = string("direction").flatMap(NavigationDirection.init(rawValue:)) else {
            throw MisttyIPC.error(.invalidArgument, "Use left, right, up, or down")
        }
        return direction
    }
}

private extension WorkspaceService {
    func handleCLI(_ request: CLIRequest) async throws -> Data {
        let encoder = JSONEncoder()
        if request.method == "getStateSnapshot" {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(state.snapshot { pane in
                agents.restorableSession(pane, worker: worker(pane.identity))
            })
        }
        guard let response = try await dispatchCLI(request) else { return Data("{}".utf8) }
        return try encoder.encode(response)
    }

    func dispatchCLI(_ request: CLIRequest) async throws -> (any Encodable)? {
        let name = request.string("name")
        let exec = request.string("exec")
        switch request.method {
        case "registerAgent", "reportAgent", "endAgent", "setPaneStatus":
            guard let id = request.integer("paneId"), id > 0 else {
                throw MisttyIPC.error(.invalidArgument, "Expected a positive pane ID")
            }
            let (pane, _) = try state.pane(id)
            let instance = request.string("instance").flatMap(UUID.init(uuidString:))
            guard instance == pane.identity.instance ||
                    (request.method == "setPaneStatus" && request.params["instance"] == nil) else {
                throw MisttyIPC.error(.invalidArgument, "Pane instance is stale")
            }
            guard let worker = worker(pane.identity) else { throw WorkspaceError.notFound }
            return try agents.handle(request, worker: worker)
        case "createWindow":
            _ = try generated(.createWindow())
            return try windowResponse(state.activeWindowID)
        case "listWindows":
            return state.windows.map { WindowResponse(id: $0.id, sessionCount: $0.sessions.count) }
        case "getWindow":
            return try windowResponse(request.id())
        case "closeWindow":
            _ = try generated(.closeWindow(request.id()))
        case "focusWindow":
            _ = try generated(.focusWindow(request.id()))

        case "createSession":
            let target = try request.params["windowID"] == nil ? state.activeWindowID : request.id("windowID")
            guard let target, state.windows.contains(where: { $0.id == target }) else {
                throw MisttyIPC.error(.invalidArgument, "No matching window. Pass --window or focus a window first")
            }
            let directory = request.string("directory").map { URL(filePath: $0) } ?? launcher.home
            _ = try generated(.createSession(window: target, name: name ?? "Default", directory: directory,
                                             customName: name, exec: exec))
            guard let session = state.windows.first(where: { $0.id == target })?.activeSession else {
                throw WorkspaceError.invalidOperation
            }
            return sessionResponse(session, target)
        case "listSessions":
            return state.windows.flatMap { window in window.sessions.map { sessionResponse($0, window.id) } }
        case "getSession", "reparentSession":
            let id = try request.id()
            if request.method == "reparentSession" {
                let path = try request.required("directory")
                let directory = URL(filePath: (path as NSString).expandingTildeInPath)
                var isDirectory: ObjCBool = false
                guard !path.isEmpty, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { throw MisttyIPC.error(.invalidArgument, "Directory does not exist") }
                _ = try generated(.reparentSession(id, directory))
            }
            let (session, window) = try state.session(id)
            return sessionResponse(session, window)
        case "closeSession":
            _ = try generated(.closeSession(request.id()))

        case "createTab":
            let id = try request.id("sessionId")
            _ = try generated(.createTab(session: id, title: name, exec: exec))
            let (session, window) = try state.session(id)
            guard let tab = session.activeTab else { throw WorkspaceError.invalidOperation }
            return tab.response(window)
        case "listTabs":
            let (session, window) = try state.session(request.id("sessionId"))
            return session.tabs.map { $0.response(window) }
        case "getTab", "renameTab":
            let id = try request.id()
            if request.method == "renameTab" { _ = try generated(.renameTab(id, request.required("name"))) }
            let (tab, window) = try state.tab(id)
            return tab.response(window)
        case "closeTab":
            _ = try generated(.closeTab(request.id()))

        case "createPane":
            let (tab, window) = try state.tab(request.id("tabId"))
            guard let source = tab.activePane else { throw WorkspaceError.notFound }
            let direction: SplitDirection = request.string("direction") == "horizontal" ? .horizontal : .vertical
            _ = try generated(.split(source.identity, direction))
            guard let pane = try state.tab(tab.id).0.activePane else { throw WorkspaceError.invalidOperation }
            return paneResponse(pane, window)
        case "listPanes":
            let (tab, window) = try state.tab(request.id("tabId"))
            return tab.panes.map { paneResponse($0, window) }
        case "getPane", "activePane", "focusPane":
            let (pane, window) = try state.pane(request.method == "activePane" ? 0 : request.id())
            if request.method == "focusPane" { _ = try generated(.focusPane(pane.identity)) }
            return paneResponse(pane, window)
        case "closePane":
            let (pane, _) = try state.pane(request.id())
            _ = try generated(.closePane(pane.identity))
        case "focusPaneByDirection":
            let (session, window) = try state.session(request.id("sessionId", defaultActive: true))
            guard let pane = session.activeTab?.activePane else { throw WorkspaceError.notFound }
            _ = try generated(.navigate(pane.identity, request.direction()))
            guard let target = state.activePane else { throw WorkspaceError.notFound }
            return paneResponse(target, window)
        case "resizePane":
            let (pane, _) = try state.pane(request.id())
            let direction = try request.direction()
            guard let amount = request.integer("amount") else { throw MisttyIPC.error(.invalidArgument, "Invalid amount") }
            let delta = CGFloat(amount) / 100 * (direction == .left || direction == .up ? -1 : 1)
            let axis: SplitDirection = direction == .left || direction == .right ? .horizontal : .vertical
            _ = try generated(.resize(pane.identity, delta: delta, along: axis))
        case "getText", "sendKeys", "runCommand", "checkedSendKeys", "checkedRunCommand":
            let id = try request.id("paneId", defaultActive: true)
            let check = try request.checkedTarget()
            let (pane, _) = try state.pane(id)
            if let check, check.epoch != epoch || check.instance != pane.identity.instance {
                throw MisttyIPC.error(.invalidArgument, "Pane target is stale")
            }
            guard let worker = worker(pane.identity) else { throw WorkspaceError.notFound }
            if request.method == "getText" { return try await GetTextResponse(text: worker.gridText()) }
            let command = request.method == "runCommand" || request.method == "checkedRunCommand"
            let text = try request.required(command ? "command" : "keys")
            var bytes = Data(text.utf8)
            if command { bytes.append(10) }
            try await worker.enqueueInput(bytes)

        case "closePopup":
            _ = try generated(.closePopup(request.id("popupId")))
        case "openPopup", "togglePopup", "listPopups":
            return try popupCommand(request)
        case "getVersion":
            let info = Bundle(url: bundleURL)?.infoDictionary
            return VersionResponse(version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
                                   bundleIdentifier: info?["CFBundleIdentifier"] as? String ?? "unknown")
        case "reloadConfig":
            try reloadConfig()
        default:
            throw MisttyIPC.error(.operationFailed, "Unknown method or requires a GUI: \(request.method)")
        }
        return nil
    }

    func popupCommand(_ request: CLIRequest) throws -> any Encodable {
        let (session, window) = try state.session(request.id("sessionId", defaultActive: true))
        if request.method == "listPopups" {
            return session.popups.map { $0.response(window, active: session.activePopupID) }
        }
        let name = try request.required("name")
        if request.method == "togglePopup" {
            guard let definition = popups.first(where: { $0.name == name }) else {
                throw MisttyIPC.error(.entityNotFound, "Popup definition not found in config")
            }
            _ = try generated(.togglePopup(session: session.id, definition: definition))
        } else {
            let definition = try PopupDefinition(name: name, command: request.required("exec"),
                                                 width: request.params["width"] as? Double ?? 0.8,
                                                 height: request.params["height"] as? Double ?? 0.8,
                                                 closeOnExit: request.params["closeOnExit"] as? Bool ?? false)
            _ = try generated(.openPopup(session: session.id, definition: definition))
        }
        let (updated, _) = try state.session(session.id)
        guard let popup = updated.popups.first(where: { $0.definition.name == name }) else {
            throw WorkspaceError.invalidOperation
        }
        return popup.response(window, active: updated.activePopupID)
    }

    func windowResponse(_ id: Int?) throws -> WindowResponse {
        guard let window = state.windows.first(where: { $0.id == id }) else { throw WorkspaceError.notFound }
        return WindowResponse(id: window.id, sessionCount: window.sessions.count)
    }

    func sessionResponse(_ session: WorkspaceSession, _ window: Int) -> SessionResponse {
        SessionResponse(id: session.id, window: window, name: session.name, directory: session.directory.path,
                        tabCount: session.tabs.count, tabIds: session.tabs.map(\.id),
                        isActive: state.activeSession?.id == session.id)
    }

    func paneResponse(_ pane: WorkspacePane, _ window: Int) -> PaneResponse {
        PaneResponse(id: pane.id, window: window, directory: pane.directory.path,
                     epoch: epoch, instance: pane.identity.instance,
                     agent: pane.attention.agent, status: pane.attention.status,
                     unread: pane.attention.unread, needsAttention: pane.attention.needsAttention,
                     notificationTitle: pane.attention.notificationTitle,
                     notificationBody: pane.attention.notificationBody)
    }
}

private extension WorkspaceState {
    func session(_ id: Int) throws -> (WorkspaceSession, Int) {
        let target = id == 0 ? activeSession?.id : id
        for window in windows {
            if let session = window.sessions.first(where: { $0.id == target }) { return (session, window.id) }
        }
        throw MisttyIPC.error(.entityNotFound, "Session \(id) not found")
    }

    func tab(_ id: Int) throws -> (WorkspaceTab, Int) {
        for window in windows {
            for session in window.sessions {
                if let tab = session.tabs.first(where: { $0.id == id }) { return (tab, window.id) }
            }
        }
        throw MisttyIPC.error(.entityNotFound, "Tab \(id) not found")
    }

    func pane(_ id: Int) throws -> (WorkspacePane, Int) {
        let target = id == 0 ? activePane?.id : id
        for window in windows {
            for session in window.sessions {
                for tab in session.tabs {
                    if let pane = tab.panes.first(where: { $0.id == target }) { return (pane, window.id) }
                }
                if let popup = session.popups.first(where: { $0.pane.id == target }) {
                    return (popup.pane, window.id)
                }
            }
        }
        throw MisttyIPC.error(.entityNotFound, "Pane \(id) not found")
    }
}

private extension WorkspaceTab {
    func response(_ window: Int) -> TabResponse {
        TabResponse(id: id, window: window, title: displayTitle, paneCount: panes.count, paneIds: panes.map(\.id))
    }
}

private extension WorkspacePopup {
    func response(_ window: Int, active: Int?) -> PopupResponse {
        PopupResponse(id: id, window: window, name: definition.name, command: definition.command,
                      isVisible: id == active, paneId: pane.id)
    }
}

extension WorkspaceState {
    func snapshot(sessionForPane: (WorkspacePane) -> AgentSessionSnapshot?) throws -> WorkspaceSnapshot {
        let snapshots = try windows.map { window in
            let sessions = try window.sessions.map { session in
                let tabs = try session.tabs.map { tab in
                    let panes = Dictionary(uniqueKeysWithValues: tab.panes.map { pane in
                        var copy = pane
                        copy.agentSession = sessionForPane(pane)
                        return (pane.id, copy)
                    })
                    return try TabSnapshot(id: tab.id, customTitle: tab.customTitle, directory: tab.directory,
                                           layout: tab.layout.root.snapshot(panes), activePaneID: tab.activePaneID)
                }
                return SessionSnapshot(id: session.id, name: session.name, customName: session.customName,
                                       directory: session.directory, sshCommand: session.sshCommand,
                                       lastActivatedAt: session.lastActivatedAt, tabs: tabs,
                                       activeTabID: session.activeTabID)
            }
            return WindowSnapshot(id: window.id, sessions: sessions, activeSessionID: window.activeSessionID)
        }
        return WorkspaceSnapshot(version: WorkspaceSnapshot.currentVersion, windows: snapshots,
                                 activeWindowID: activeWindowID)
    }
}

private extension PaneLayoutNode {
    func snapshot(_ panes: [Int: WorkspacePane]) throws -> LayoutNodeSnapshot {
        switch self {
        case .empty: throw WorkspaceError.invalidOperation
        case let .leaf(id):
            guard let pane = panes[id] else { throw WorkspaceError.notFound }
            return .leaf(pane: PaneSnapshot(id: id, directory: pane.directory,
                                            currentWorkingDirectory: pane.currentWorkingDirectory,
                                            agentSession: pane.agentSession))
        case let .split(axis, a, b, ratio):
            return try .split(direction: axis == .horizontal ? .horizontal : .vertical,
                              a: a.snapshot(panes), b: b.snapshot(panes), ratio: ratio)
        }
    }
}
