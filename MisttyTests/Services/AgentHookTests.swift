import XCTest

@testable import Mistty

@testable import MisttyShared

final class AgentHookTests: XCTestCase {
  func testClaudeEvents() throws {
    func event(_ name: String) throws -> HookAction? {
      try AgentHook.action(agent: "claude", input: Data("{\"hook_event_name\":\"\(name)\"}".utf8))
    }
    XCTAssertEqual(try event("SessionStart"), .status(.idle))
    XCTAssertEqual(try event("PermissionRequest"), .status(.needsInput))
    XCTAssertEqual(try event("Stop"), .status(.done))
    XCTAssertEqual(try event("SessionEnd"), .end)
    XCTAssertNil(try event("SubagentStop"))
  }

  func testClaudeReportsLifecycleWithoutReadingConversationContent() throws {
    let transitions: [(String, HookAction)] = [
      ("UserPromptSubmit", .status(.working)),
      ("PreToolUse", .status(.working)),
      ("PostToolUse", .status(.working)),
      ("PostToolUseFailure", .status(.working)),
      ("Interrupt", .status(.idle)),
      ("Stop", .status(.done)),
      ("StopFailure", .status(.idle)),
    ]

    for (name, action) in transitions {
      let data = try JSONSerialization.data(withJSONObject: [
        "hook_event_name": name, "session_id": "root", "prompt": ["unused"],
        "last_assistant_message": "Do you want to continue?", "tool_input": ["unused": true],
      ])
      let event = try AgentHook.event(agent: "claude", input: data)
      XCTAssertEqual(event?.action, action, name)
      XCTAssertEqual(event?.sessionID, "root", name)
    }

    let interrupt = Data(#"{"hook_event_name":"PostToolUseFailure","is_interrupt":true}"#.utf8)
    XCTAssertEqual(try AgentHook.action(agent: "claude", input: interrupt), .status(.idle))
  }

  func testClaudeQuestionWaitsUntilAnsweredOrCancelled() throws {
    for (name, status) in [
      ("PreToolUse", AgentStatus.working),
      ("PermissionRequest", .needsInput),
      ("PostToolUse", .working),
      ("Interrupt", .idle),
    ] {
      let input = Data(#"{"hook_event_name":"\#(name)","tool_name":"AskUserQuestion","session_id":"root"}"#.utf8)
      let event = try XCTUnwrap(AgentHook.event(agent: "claude", input: input))
      XCTAssertEqual(event.action, .status(status), name)
      XCTAssertEqual(event.sessionID, "root")
    }
  }

  func testClaudeIgnoresNestedUnknownAndUnverifiedEvents() throws {
    let events = [
      #"{"hook_event_name":"SubagentStart","agent_id":"nested"}"#,
      #"{"hook_event_name":"Stop","agent_id":"nested","session_id":"root"}"#,
      #"{"hook_event_name":"PermissionRequest","tool_name":"AskUserQuestion","agent_id":"nested"}"#,
      #"{"hook_event_name":"Notification","notification_type":"permission_prompt"}"#,
      #"{"hook_event_name":"PermissionDenied"}"#,
      #"{"hook_event_name":"Unknown"}"#,
    ]
    for event in events {
      XCTAssertNil(try AgentHook.action(agent: "claude", input: Data(event.utf8)), event)
    }

    let rootWithAgentType = Data(#"{"hook_event_name":"Stop","agent_type":"reviewer"}"#.utf8)
    XCTAssertEqual(try AgentHook.action(agent: "claude", input: rootWithAgentType), .status(.done))
    XCTAssertThrowsError(try AgentHook.action(agent: "claude", input: Data("not JSON".utf8)))
  }

  func testClaudePermissionRecoveryVersionFloor() {
    for path in [
      "/Users/test/.local/share/claude/versions/2.1.335",
      "/Users/test/.local/share/claude/versions/2.1.346",
      "/tmp/claude/versions/bundles/2.1.351@f4f43b9b4fde.0c15ea0d/claude.app/Contents/MacOS/claude",
      "/opt/homebrew/Caskroom/claude-code/2.2.0/claude",
      "/opt/homebrew/Caskroom/claude-code@latest/3.0.0/claude",
    ] {
      XCTAssertTrue(AgentLaunch.supportsClaudePermissionRecovery(at: path), path)
    }
    for path in [
      "/Users/test/.local/share/claude/versions/2.1.334",
      "/Users/test/.local/share/claude/versions/2.1.335-beta",
      "/Users/test/.local/share/claude/versions/2.1.+335",
      "/Users/test/.local/share/claude/versions/2.1",
      "/opt/homebrew/Caskroom/claude-code/2.1.332/claude",
      "/opt/homebrew/Caskroom/other/2.1.346/claude",
      "/tmp/claude/versions/bundles/2.1.334@abc/claude.app/Contents/MacOS/claude",
      "/tmp/claude/versions/bundles/2.1.351-beta@abc/claude.app/Contents/MacOS/claude",
      "/tmp/claude/versions/bundles/2.1.351@abc/other.app/Contents/MacOS/claude",
      "/tmp/other/versions/bundles/2.1.351@abc/claude.app/Contents/MacOS/claude",
      "/usr/local/bin/claude",
    ] {
      XCTAssertFalse(AgentLaunch.supportsClaudePermissionRecovery(at: path), path)
    }
  }

  @MainActor
  func testClaudePermissionWaitingUsesRunningExecutableVersion() async throws {
    let store = WindowsStore()
    let session = store.createWindow().createSession(name: "test", directory: URL(fileURLWithPath: "/tmp"))
    let pane = try XCTUnwrap(session.activeTab?.activePane)
    let service = MisttyIPCService(windowsStore: store)
    let launch = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))

    for status in ["working", "needs-input"] {
      let report = await request(
        "reportAgent", launch: launch, service: service,
        extra: ["sessionID": "root", "status": status])
      XCTAssertNil(report)
      XCTAssertEqual(pane.attention.status, .working)
    }

    let files = FileManager.default
    let tempDirectory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let releases = tempDirectory.appendingPathComponent(
      "claude/versions/bundles/2.1.351@f4f43b9b4fde.0c15ea0d/claude.app/Contents/MacOS")
    try files.createDirectory(at: releases, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: tempDirectory) }

    let executable = releases.appendingPathComponent("claude")
    try files.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
    let process = Process()
    process.executableURL = executable
    process.arguments = ["30"]
    try process.run()
    defer {
      process.terminate()
      process.waitUntilExit()
    }

    let supported = try XCTUnwrap(pane.registerAgent(pid: process.processIdentifier, agent: "claude", store: store))
    let start = await request(
      "reportAgent", launch: supported, service: service,
      extra: ["hook": "SessionStart", "sessionID": "old-root", "status": "idle"])
    XCTAssertNil(start)
    let end = await request(
      "endAgent", launch: supported, service: service,
      extra: ["hook": "SessionEnd", "sessionID": "old-root"])
    XCTAssertNil(end)
    let restart = await request(
      "reportAgent", launch: supported, service: service,
      extra: ["hook": "SessionStart", "sessionID": "new-root", "status": "idle"])
    XCTAssertNil(restart)
    let working = await request(
      "reportAgent", launch: supported, service: service,
      extra: ["sessionID": "new-root", "status": "working"])
    XCTAssertNil(working)
    let report = await request(
      "reportAgent", launch: supported, service: service,
      extra: ["sessionID": "new-root", "status": "needs-input"])
    XCTAssertNil(report)
    store.record(.osc("Claude", "Question"), paneID: pane.id, viewed: false)
    XCTAssertEqual(pane.attention.status, .needsInput)
    XCTAssertEqual(store.attentionRows.first?.reason, .waiting)
  }

  @MainActor
  func testClaudeSessionChangeKeepsLaunchAndRejectsLateHooks() async throws {
    let store = WindowsStore()
    let session = store.createWindow().createSession(name: "test", directory: URL(fileURLWithPath: "/tmp"))
    let pane = try XCTUnwrap(session.activeTab?.activePane)
    let service = MisttyIPCService(windowsStore: store)
    let launch = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))

    func hook(_ name: String, _ id: String, line: UInt = #line) async throws -> MisttyIPC.ErrorCode? {
      let input = try JSONSerialization.data(withJSONObject: ["hook_event_name": name, "session_id": id])
      let event = try XCTUnwrap(AgentHook.event(agent: "claude", input: input), line: line)
      var extra = ["hook": event.name, "sessionID": id]
      if case .status(let status) = event.action { extra["status"] = status.rawValue }
      return await request(
        event.action == .end ? "endAgent" : "reportAgent", launch: launch, service: service, extra: extra)
    }

    for name in ["SessionStart", "Stop", "SessionEnd"] {
      let error = try await hook(name, "first")
      XCTAssertNil(error)
    }
    XCTAssertNil(pane.attention.status)
    XCTAssertTrue(store.attentionRows.isEmpty)
    XCTAssertEqual(pane.agentLaunch?.launch.generation, launch.generation)
    let late = try await hook("Stop", "first")
    XCTAssertEqual(late, .invalidArgument)
    for name in ["SessionStart", "UserPromptSubmit"] {
      let error = try await hook(name, "second")
      XCTAssertNil(error)
    }
    for name in ["SessionEnd", "Stop", "SessionStart"] {
      let error = try await hook(name, "first")
      XCTAssertEqual(error, .invalidArgument)
    }
    XCTAssertEqual(pane.agentLaunch?.launch.sessionID, "second")
    XCTAssertEqual(pane.attention.status, .working)
  }

  @MainActor
  func testSessionlessReportsAreAcceptedUntilLaunchBindsSession() async throws {
    let store = WindowsStore()
    let session = store.createWindow().createSession(name: "test", directory: URL(fileURLWithPath: "/tmp"))
    let pane = try XCTUnwrap(session.activeTab?.activePane)
    let service = MisttyIPCService(windowsStore: store)
    let legacy = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))

    let legacyReport = await request(
      "reportAgent", launch: legacy, service: service, extra: ["status": "needs-input"])
    XCTAssertNil(legacyReport)
    XCTAssertNil(pane.agentLaunch?.launch.sessionID)
    XCTAssertEqual(pane.attention.status, .needsInput)

    let legacyEnd = await request("endAgent", launch: legacy, service: service, extra: [:])
    XCTAssertNil(legacyEnd)
    XCTAssertNil(pane.agentLaunch)

    let bound = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "claude", store: store))
    let boundReport = await request(
      "reportAgent", launch: bound, service: service, extra: ["sessionID": "root", "status": "working"])
    XCTAssertNil(boundReport)
    XCTAssertEqual(pane.agentLaunch?.launch.sessionID, "root")

    let missingReport = await request(
      "reportAgent", launch: bound, service: service, extra: ["status": "done"])
    XCTAssertEqual(missingReport, .invalidArgument)
    let missingEnd = await request("endAgent", launch: bound, service: service, extra: [:])
    XCTAssertEqual(missingEnd, .invalidArgument)
    XCTAssertEqual(pane.attention.status, .working)
    XCTAssertEqual(pane.agentLaunch?.launch.sessionID, "root")
  }

  @MainActor
  func testRestoredCompletionSurvivesRegistrationAndMatchingSessionStart() async throws {
    let skipSurfaceCreation = TerminalSurfaceView.skipSurfaceCreation
    TerminalSurfaceView.skipSurfaceCreation = true
    defer { TerminalSurfaceView.skipSurfaceCreation = skipSurfaceCreation }
    for agent in ["claude", "codex"] {
      let id = UUID().uuidString.lowercased()
      let store = WindowsStore()
      let tab = store.createWindow().createSession(name: "test", directory: URL(fileURLWithPath: "/tmp")).tabs[0]
      tab.splitActivePane(direction: .horizontal)
      for pane in tab.panes {
        _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: agent, store: store))
        XCTAssertTrue(pane.bindAgentSession(id, starting: true))
        store.record(.agent(agent, .done), paneID: pane.id, viewed: pane === tab.panes[0])
        store.record(.osc("unrelated", "notification"), paneID: pane.id, viewed: false)
      }

      let data = try JSONEncoder().encode(store.takeSnapshot())
      let restored = WindowsStore()
      restored.restore(from: try JSONDecoder().decode(WorkspaceSnapshot.self, from: data), config: RestoreConfig())
      let window = try XCTUnwrap(restored.pendingRestoreStates.first)
      restored.registerRestoredWindow(window)
      let panes = window.sessions[0].tabs[0].panes
      let service = MisttyIPCService(windowsStore: restored)
      XCTAssertEqual(restored.attentionCounts, AttentionCounts(completed: 1, idle: 1, pending: 1))
      XCTAssertEqual(restored.attentionRows.map(\.id), [panes[1].id])
      XCTAssertEqual(restored.attentionRows.first?.reason, .completed)

      for pane in panes {
        let unread = pane === panes[1]
        XCTAssertFalse(pane.attention.oscUnread)
        _ = pane.surfaceView
        let launch = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: agent, store: restored))
        XCTAssertEqual(pane.attention.status, unread ? .done : .idle)
        XCTAssertEqual(pane.attention.agentUnread, unread)
        for _ in 0..<2 {
          let start = await request("reportAgent", launch: launch, service: service,
            extra: ["hook": "SessionStart", "sessionID": id, "status": "idle"])
          XCTAssertNil(start)
          XCTAssertEqual(pane.attention.status, unread ? .done : .idle)
          XCTAssertEqual(pane.attention.agentUnread, unread)
        }
        let working = await request("reportAgent", launch: launch, service: service,
          extra: ["sessionID": id, "status": "working"])
        XCTAssertNil(working)
        XCTAssertEqual(pane.attention.status, .working)
        XCTAssertFalse(pane.attention.unread)
      }
    }
  }

  @MainActor
  func testDifferentSessionAndRealIdleEventClearRestoredCompletion() async throws {
    for differentSession in [true, false] {
      let store = WindowsStore()
      let window = store.createWindow()
      let pane = window.createSession(name: "test", directory: URL(fileURLWithPath: "/tmp")).tabs[0].panes[0]
      let id = UUID().uuidString
      _ = try XCTUnwrap(pane.registerAgent(pid: getpid(), agent: "codex", store: store))
      XCTAssertTrue(pane.bindAgentSession(id, starting: false))
      store.record(.agent("codex", .done), paneID: pane.id, viewed: false)
      store.closeWindow(window)
      _ = try XCTUnwrap(store.reopenMostRecentClosed())
      let reopened = try XCTUnwrap(store.pendingRestoreStates.first)
      store.registerRestoredWindow(reopened)
      let restored = reopened.sessions[0].tabs[0].panes[0]
      XCTAssertTrue(restored.attention.agentUnread)
      let launch = try XCTUnwrap(restored.registerAgent(pid: getpid(), agent: "codex", store: store))
      let report = await request("reportAgent", launch: launch, service: MisttyIPCService(windowsStore: store),
        extra: ["hook": differentSession ? "SessionStart" : "Interrupt",
                "sessionID": differentSession ? UUID().uuidString : id, "status": "idle"])
      XCTAssertNil(report)
      XCTAssertEqual(restored.attention.status, .idle)
      XCTAssertTrue(store.attentionRows.isEmpty)
    }
  }

  @MainActor
  func testMatchingHookSessionsAreIndependentAcrossPanes() async throws {
    let store = WindowsStore()
    let window = store.createWindow()
    let session = window.createSession(name: "test", directory: URL(fileURLWithPath: "/tmp"))
    let tab = try XCTUnwrap(session.activeTab)
    let firstPane = try XCTUnwrap(tab.activePane)
    tab.splitActivePane(direction: .horizontal)
    let secondPane = try XCTUnwrap(tab.activePane)
    let service = MisttyIPCService(windowsStore: store)

    let first = try XCTUnwrap(firstPane.registerAgent(pid: getpid(), agent: "claude", store: store))
    let second = try XCTUnwrap(secondPane.registerAgent(pid: getpid(), agent: "claude", store: store))

    for (launch, sessionID) in [(first, "first"), (second, "second")] {
      let request = await request(
        "reportAgent", launch: launch, service: service,
        extra: ["sessionID": sessionID, "status": "idle"])
      XCTAssertNil(request)
    }
    XCTAssertEqual(firstPane.agentLaunch?.launch.sessionID, "first")
    XCTAssertEqual(secondPane.agentLaunch?.launch.sessionID, "second")

    for sessionID in ["second", "", 1] as [Any] {
      let report = await request(
        "reportAgent", launch: first, service: service,
        extra: ["sessionID": sessionID, "status": "done"])
      XCTAssertEqual(report, .invalidArgument)
      let end = await request("endAgent", launch: first, service: service, extra: ["sessionID": sessionID])
      XCTAssertEqual(end, .invalidArgument)
    }
    XCTAssertEqual(firstPane.attention.status, .idle)
    XCTAssertEqual(secondPane.attention.status, .idle)

    let report = await request(
      "reportAgent", launch: second, service: service,
      extra: ["sessionID": "second", "status": "done"])
    XCTAssertNil(report)
    let end = await request("endAgent", launch: first, service: service, extra: ["sessionID": "first"])
    XCTAssertNil(end)
    XCTAssertNil(firstPane.agentLaunch)
    XCTAssertNil(firstPane.attention.status)
    XCTAssertEqual(secondPane.attention.status, .done)

    let replacement = try XCTUnwrap(firstPane.registerAgent(pid: getpid(), agent: "claude", store: store))
    let resumed = await request(
      "reportAgent", launch: replacement, service: service,
      extra: ["sessionID": "first", "status": "idle"])
    XCTAssertNil(resumed)
    let stale = await request("endAgent", launch: first, service: service, extra: ["sessionID": "first"])
    XCTAssertEqual(stale, .invalidArgument)
    XCTAssertEqual(firstPane.agentLaunch?.launch.generation, replacement.generation)
  }

  @MainActor
  private func request(
    _ method: String, launch: AgentLaunch, service: MisttyIPCService, extra: [String: Any]
  ) async -> MisttyIPC.ErrorCode? {
    let params: [String: Any] = [
      "paneId": launch.identity.id, "instance": launch.identity.instance.uuidString,
      "generation": launch.generation.uuidString,
    ]
    let code: Int? = await withCheckedContinuation { continuation in
      IPCListener.dispatch(service: service, method: method, params: params.merging(extra) { _, value in value }) {
        _, error in
        continuation.resume(returning: error.map { ($0 as NSError).code })
      }
    }
    return code.flatMap(MisttyIPC.ErrorCode.init(rawValue:))
  }
}
