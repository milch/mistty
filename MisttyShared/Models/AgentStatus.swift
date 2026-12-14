public enum AgentStatus: String, Codable, Sendable {
  case idle
  case working
  case needsInput = "needs-input"
  case done
}
