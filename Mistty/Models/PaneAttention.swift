import MisttyShared

enum AttentionEvent {
  case agent(String, AgentStatus)
  case osc(String, String)
  case review
  case exit
}

struct PaneAttention {
  private(set) var agent: String?
  private(set) var status: AgentStatus?
  private(set) var notificationTitle: String?
  private(set) var notificationBody: String?
  private(set) var agentUnread = false
  private(set) var order: UInt64?

  var oscUnread: Bool { notificationTitle != nil }
  var unread: Bool { agentUnread || oscUnread }
  var needsAttention: Bool { status == .needsInput || unread }

  mutating func apply(_ event: AttentionEvent, viewed: Bool, sequence: UInt64) {
    switch event {
    case let .agent(agent, status):
      guard self.agent != agent || self.status != status else { return }
      self.agent = agent
      self.status = status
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
      status = nil
      agentUnread = false
    }

    order = needsAttention ? order ?? sequence : nil
  }
}
