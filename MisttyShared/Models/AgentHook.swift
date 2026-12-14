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
      guard agent == "claude" || input.toolName != "AskUserQuestion" else { return nil }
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

    enum CodingKeys: String, CodingKey {
      case name = "hook_event_name"
      case sessionID = "session_id"
      case agentID = "agent_id"
      case isInterrupt = "is_interrupt"
      case toolName = "tool_name"
    }
  }
}
