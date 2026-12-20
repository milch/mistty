import XCTest

@testable import MisttyShared

final class CodexHookTests: XCTestCase {
  func testStableHookArguments() {
    let args = CodexHookArguments.make(argv: [])
    XCTAssertEqual(args, CodexHookArguments.make(argv: ["resume", "--last"]))
    XCTAssertTrue(args.contains { $0.hasPrefix("hooks.SessionStart=") })
    XCTAssertFalse(args.joined().contains("bypass-hook-trust"))
    XCTAssertTrue(CodexHookArguments.make(argv: ["exec", "task"]).isEmpty)
  }

  func testInjectedEventsCoverVerifiedLifecycle() {
    let assignments = CodexHookArguments.make(argv: []).filter { $0.hasPrefix("hooks.") }
    let names = assignments.map { $0.prefix { $0 != "=" } }
    XCTAssertEqual(names, [
      "hooks.SessionStart", "hooks.UserPromptSubmit", "hooks.PreToolUse", "hooks.PermissionRequest",
      "hooks.PostToolUse",
      "hooks.Interrupt", "hooks.Stop", "hooks.SessionEnd",
    ])
  }

  func testExplicitEventOverridesPreserveOtherLifecycleEvents() {
    let stop = #"""
      hooks.Stop=[{hooks=[{type="command",command="existing = value"}]}]
      """#
    for args in [
      ["-c", stop], ["--config", stop], ["-c=" + stop], ["--config=" + stop], ["-c" + stop],
      ["resume", "--last", "--config=" + stop],
      ["-c", "model=x", "--config", stop, "resume", "--last"],
    ] {
      let overrides = CodexHookArguments.make(argv: args)
      XCTAssertFalse(overrides.contains { $0.hasPrefix("hooks.Stop=") }, "\(args)")
      XCTAssertTrue(overrides.contains { $0.hasPrefix("hooks.SessionStart=") }, "\(args)")
    }
    XCTAssertTrue(CodexHookArguments.make(argv: ["-c", "hooks={}"]).isEmpty)
    XCTAssertEqual(CodexHookArguments.make(argv: ["--", "-c", stop]), CodexHookArguments.make(argv: []))
  }

  func testPermissionWaitingRequiresRecoveryHooks() {
    for event in ["Interrupt", "PostToolUse", "Stop"] {
      let overrides = CodexHookArguments.make(argv: ["-c", "hooks.\(event)=[]"])
      XCTAssertFalse(overrides.contains { $0.hasPrefix("hooks.PermissionRequest=") }, event)
      XCTAssertFalse(overrides.contains { $0.hasPrefix("hooks.\(event)=") }, event)
      XCTAssertTrue(overrides.contains { $0.hasPrefix("hooks.SessionStart=") }, event)
    }
    let unrelatedOverride = CodexHookArguments.make(argv: ["-c", "hooks.PreToolUse=[]"])
    XCTAssertTrue(unrelatedOverride.contains { $0.hasPrefix("hooks.PermissionRequest=") })
  }

  func testHeadlessRemoteAndTrustBypassInvocationsHaveNoHookArguments() {
    for args in [
      ["--config=model=x", "exec", "task"], ["--model", "test", "review"],
      ["agents"], ["--cloud"], ["resume", "--remote=unix://"],
      ["--dangerously-bypass-hook-trust"], ["resume", "--help"], ["--version"],
    ] {
      XCTAssertTrue(CodexHookArguments.make(argv: args).isEmpty, "\(args)")
    }
  }

  func testCodexLifecycle() throws {
    let transitions: [(String, HookAction)] = [
      ("SessionStart", .status(.idle)),
      ("UserPromptSubmit", .status(.working)),
      ("PreToolUse", .status(.working)),
      ("PermissionRequest", .status(.needsInput)),
      ("PostToolUse", .status(.working)),
      ("Interrupt", .status(.idle)),
      ("Stop", .status(.done)),
      ("SessionEnd", .end),
    ]

    for (name, action) in transitions {
      let data = try JSONSerialization.data(withJSONObject: [
        "hook_event_name": name, "session_id": "root",
        "prompt": ["unused"], "tool_input": ["unused": true],
      ])
      let event = try AgentHook.event(agent: "codex", input: data)
      XCTAssertEqual(event?.action, action, name)
      XCTAssertEqual(event?.sessionID, "root", name)
    }
  }

  func testPermissionRequestOnlySkipsAutomaticReviewForTheMatchingTurn() throws {
    let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: transcript) }
    let input = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "PermissionRequest", "tool_name": "Bash", "session_id": "root",
      "turn_id": "current", "transcript_path": transcript.path,
    ])
    func context(_ turn: String, _ reviewer: String) -> String {
      #"{"type":"turn_context","payload":{"turn_id":"\#(turn)","approvals_reviewer":"\#(reviewer)"}}"#
    }

    XCTAssertEqual(try AgentHook.action(agent: "codex", input: input), .status(.needsInput))
    for reviewer in ["auto_review", "guardian_subagent"] {
      let lines = [
        context("previous", "user"), context("current", reviewer),
        #"{"type":"response_item","payload":{"approvals_reviewer":"user"}}"#,
      ]
      try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)
      XCTAssertNil(try AgentHook.action(agent: "codex", input: input))
      XCTAssertEqual(try AgentHook.action(agent: "claude", input: input), .status(.needsInput))
    }

    let previous = context("previous", "auto_review")
    for lines in [[previous], [previous, context("current", "user")], ["invalid"]] {
      try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)
      XCTAssertEqual(try AgentHook.action(agent: "codex", input: input), .status(.needsInput))
    }
  }

  func testCodexIgnoresNestedAndUnsupportedEvents() throws {
    for payload in [
      #"{"hook_event_name":"SubagentStart","agent_id":"nested","session_id":"root"}"#,
      #"{"hook_event_name":"SubagentStop","agent_id":"nested","session_id":"root"}"#,
      #"{"hook_event_name":"PreToolUse","agent_id":"nested","session_id":"child"}"#,
      #"{"hook_event_name":"PostToolUseFailure","session_id":"root"}"#,
      #"{"hook_event_name":"StopFailure","session_id":"root"}"#,
      #"{"hook_event_name":"Unknown","session_id":"root"}"#,
    ] {
      XCTAssertNil(try AgentHook.action(agent: "codex", input: Data(payload.utf8)), payload)
    }
  }
}
