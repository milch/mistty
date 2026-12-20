import Foundation

public enum HookAction: Equatable, Sendable {
  case status(AgentStatus)
  case end
}

public enum AgentHook {
  public static func action(agent: String, input: Data) throws -> HookAction? {
    try event(agent: agent, input: input)?.action
  }

  public static func event(agent: String, input: Data) throws
    -> (action: HookAction, sessionID: String?, name: String, isQuestion: Bool)?
  {
    guard agent == "claude" || agent == "codex" else { return nil }
    let input = try JSONDecoder().decode(HookInput.self, from: input)
    guard input.agentID == nil else { return nil }

    let action: HookAction
    switch input.name {
    case "SessionStart", "Interrupt":
      action = .status(.idle)
    case "StopFailure" where agent == "claude":
      action = .status(.idle)
    case "UserPromptSubmit", "PreToolUse", "PostToolUse":
      action = .status(.working)
    case "PostToolUseFailure" where agent == "claude":
      action = .status(input.isInterrupt == true ? .idle : .working)
    case "PermissionRequest":
      if agent == "codex", input.toolName == "AskUserQuestion" || input.usesCodexAutoReview {
        return nil
      }
      action = .status(.needsInput)
    case "Stop":
      action = .status(.done)
    case "SessionEnd":
      action = .end
    default:
      return nil
    }
    return (action, input.sessionID, input.name, input.toolName == "AskUserQuestion")
  }

  private struct HookInput: Decodable {
    let name: String
    let sessionID: String?
    let agentID: String?
    let isInterrupt: Bool?
    let toolName: String?
    let turnID: String?
    let transcriptPath: String?

    enum CodingKeys: String, CodingKey {
      case name = "hook_event_name"
      case sessionID = "session_id"
      case agentID = "agent_id"
      case isInterrupt = "is_interrupt"
      case toolName = "tool_name"
      case turnID = "turn_id"
      case transcriptPath = "transcript_path"
    }

    var usesCodexAutoReview: Bool {
      guard let turnID, !turnID.isEmpty, let transcriptPath, transcriptPath.hasPrefix("/"),
        let context = try? CodexTurnContext.latest(at: URL(fileURLWithPath: transcriptPath)),
        context.payload.turnID == turnID
      else { return false }
      return ["auto_review", "guardian_subagent"].contains(context.payload.reviewer)
    }
  }

  private struct CodexTurnContext: Decodable {
    let type: String
    let payload: Payload

    struct Payload: Decodable {
      let turnID: String
      let reviewer: String

      enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case reviewer = "approvals_reviewer"
      }
    }

    static func latest(at url: URL) throws -> Self? {
      guard url.pathExtension == "jsonl",
        try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
      else { return nil }
      let data = try Data(contentsOf: url, options: .alwaysMapped)
      let marker = Data(#""turn_context""#.utf8)
      let newline = Data([0x0a])
      var end = data.endIndex
      while let match = data.range(of: marker, options: .backwards, in: 0..<end) {
        let start = data.range(of: newline, options: .backwards, in: 0..<match.lowerBound)?.upperBound ?? 0
        let stop = data.range(of: newline, in: match.upperBound..<end)?.lowerBound ?? end
        if let record = try? JSONDecoder().decode(Self.self, from: data[start..<stop]),
          record.type == "turn_context"
        {
          return record
        }
        end = start
      }
      return nil
    }
  }
}
