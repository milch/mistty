import MisttyShared

struct AttentionRow: Equatable, Identifiable {
  enum Reason: Equatable {
    case waiting
    case completed
    case notification
  }

  let id: Int
  let windowID: Int
  let title: String
  let session: String
  let agent: String?
  let status: AgentStatus?
  let summary: String?
  let reason: Reason
  let unread: Bool
  let order: UInt64
}

private extension PaneAttention {
  var completionReviewed: Bool { status == .done && !agentUnread }

  var reason: AttentionRow.Reason? {
    guard needsAttention else { return nil }
    if status == .needsInput { return .waiting }
    if agentUnread && status == .done { return .completed }
    return .notification
  }
}

extension MisttyTab {
  var sidebarAgentStatus: AgentStatus? {
    let statuses = Set(panes.compactMap { $0.attention.completionReviewed ? nil : $0.attention.status })
    return [AgentStatus.needsInput, .working, .done, .idle].first { statuses.contains($0) }
  }

  var unreadReason: AttentionRow.Reason? {
    guard hasUnread else { return nil }
    if panes.contains(where: { $0.attention.reason == .waiting }) { return .waiting }
    if panes.contains(where: { $0.attention.reason == .completed }) { return .completed }
    return .notification
  }
}

struct AttentionCounts: Equatable {
  var waiting = 0
  var running = 0
  var completed = 0
  var idle = 0
  var notifications = 0
  var pending = 0

  var tracked: Int { waiting + running + completed + idle }
}

enum AttentionReview: Equatable {
  case none
  case focus(Int)
  case picker
}

extension WindowsStore {
  func record(_ event: AttentionEvent, paneID: Int, viewed: Bool) {
    guard let (_, _, _, pane) = pane(byId: paneID) else { return }

    #if DEBUG
    let previousStatus = pane.attention.status
    #endif
    attentionSequence += 1
    pane.attention.apply(event, viewed: viewed, sequence: attentionSequence)
    #if DEBUG
    let source: String
    switch event {
    case .agent: source = "agent"
    case .osc: source = "notification"
    case .review: source = "review"
    case .exit: source = "exit"
    }
    AgentTrace.log(
      paneID,
      "source=\(source) status=\(previousStatus?.rawValue ?? "none")->\(pane.attention.status?.rawValue ?? "none") "
        + "viewed=\(viewed) unread=\(pane.attention.unread) attention=\(pane.attention.needsAttention)")
    #endif
    updateDockBadge()
  }

  var attentionRows: [AttentionRow] {
    var rows: [AttentionRow] = []
    for window in windows {
      for session in window.sessions {
        for tab in session.tabs {
          for pane in tab.panes {
            let attention = pane.attention
            guard let order = attention.order, let reason = attention.reason else { continue }

            let notification = [attention.notificationTitle, attention.notificationBody]
              .compactMap { $0 }
              .filter { !$0.isEmpty }
              .joined(separator: " — ")
            rows.append(AttentionRow(
              id: pane.id, windowID: window.id, title: pane.processTitle ?? tab.displayTitle,
              session: session.sidebarLabel, agent: attention.agent, status: attention.status,
              summary: notification.isEmpty ? nil : notification, reason: reason,
              unread: attention.unread, order: order
            ))
          }
        }
      }
    }
    return rows.sorted { $0.order < $1.order }
  }

  var attentionCounts: AttentionCounts {
    let panes = windows.flatMap(\.sessions).flatMap(\.tabs).flatMap(\.panes)
    var counts = AttentionCounts()
    for pane in panes {
      let attention = pane.attention
      if let reason = attention.reason {
        counts.pending += 1
        if reason == .notification { counts.notifications += 1 }
      }
      switch attention.completionReviewed ? .idle : attention.status {
      case .needsInput: counts.waiting += 1
      case .working: counts.running += 1
      case .done: counts.completed += 1
      case .idle: counts.idle += 1
      case nil: break
      }
    }
    return counts
  }

  var attentionReview: AttentionReview {
    let rows = attentionRows
    guard let first = rows.first else { return .none }
    return rows.count == 1 ? .focus(first.id) : .picker
  }
}
