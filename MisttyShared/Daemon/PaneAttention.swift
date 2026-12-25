import Foundation

package enum AttentionEvent: Sendable {
  case agent(String, AgentStatus)
  case osc(String, String)
  case review
  case exit
}

package struct PaneAttention: Codable, Equatable, Sendable {
  package init() {}

  package private(set) var sequence: UInt64 = 0
  package private(set) var agent: String?
  private var reportedStatus: AgentStatus?
  package private(set) var notificationTitle: String?
  package private(set) var notificationBody: String?
  package private(set) var agentUnread = false
  package private(set) var order: UInt64?

  private enum CodingKeys: String, CodingKey {
    case sequence, agent, notificationTitle, notificationBody, agentUnread, order
    case reportedStatus = "status"
  }

  package var completion: AgentSessionSnapshot.Completion? {
    guard reportedStatus == .done else { return nil }
    return agentUnread ? .unread : .reviewed
  }

  package var status: AgentStatus? {
    completion == .reviewed ? .idle : reportedStatus
  }

  package var oscUnread: Bool { notificationTitle != nil }
  package var unread: Bool { agentUnread || oscUnread }
  package var needsAttention: Bool { status == .needsInput || unread }

  package mutating func recordBell(sequence: UInt64) {
    self.sequence = sequence
  }

  package mutating func apply(_ event: AttentionEvent, viewed: Bool, sequence: UInt64) {
    switch event {
    case let .agent(agent, status):
      guard self.agent != agent || reportedStatus != status else { return }
      self.agent = agent
      reportedStatus = status
      agentUnread = !viewed && (status == .needsInput || status == .done)
    case let .osc(title, body):
      notificationTitle = viewed ? nil : clampNotificationText(title)
      notificationBody = viewed ? nil : clampNotificationText(body)
    case .review:
      agentUnread = false
      notificationTitle = nil
      notificationBody = nil
    case .exit:
      agent = nil
      reportedStatus = nil
      agentUnread = false
    }

    self.sequence = sequence
    order = needsAttention ? order ?? sequence : nil
  }
}

/// Resolve the title shown in a macOS notification. OSC 9 carries no title,
/// so fall back through the emitting pane's process title, then the session
/// label, then a constant. Whitespace-only values are treated as empty.
package func resolveNotificationTitle(
  rawTitle: String, processTitle: String?, sessionLabel: String
) -> String {
  let raw = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
  if !raw.isEmpty { return raw }
  if let processTitle = processTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
    !processTitle.isEmpty
  {
    return processTitle
  }
  let label = sessionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
  if !label.isEmpty { return label }
  return "Mistty"
}

/// Cap program-controlled notification text. OSC 9 title/body come straight
/// from whatever runs in the pane; unbounded strings cost memory in the
/// notification store and make spoofing/spam cheap. 256 chars is far beyond
/// what a macOS banner can display.
package func clampNotificationText(_ text: String, limit: Int = 256) -> String {
  text.count <= limit ? text : String(text.prefix(limit))
}
