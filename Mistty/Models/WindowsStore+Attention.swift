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

struct AttentionCounts: Equatable {
  var waiting = 0
  var running = 0
  var completed = 0
  var tracked = 0
}

extension WindowsStore {
  func record(_ event: AttentionEvent, paneID: Int, viewed: Bool) {
    guard let (_, _, _, pane) = pane(byId: paneID) else { return }

    #if DEBUG
    let previousStatus = pane.attention.status
    #endif
    let previousOrder = pane.attention.order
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
    if case .review = event, let previousOrder, pane.attention.order == nil {
      attentionCursor = (paneID, previousOrder)
    }
    updateDockBadge()
  }

  var attentionRows: [AttentionRow] {
    var rows: [AttentionRow] = []
    for window in windows {
      for session in window.sessions {
        for tab in session.tabs {
          for pane in tab.panes {
            let attention = pane.attention
            guard let order = attention.order else { continue }

            let reason: AttentionRow.Reason
            if attention.status == .needsInput {
              reason = .waiting
            } else if attention.agentUnread && attention.status == .done {
              reason = .completed
            } else {
              reason = .notification
            }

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
      guard let status = pane.attention.status else { continue }
      counts.tracked += 1
      switch status {
      case .needsInput: counts.waiting += 1
      case .working: counts.running += 1
      case .done: counts.completed += 1
      case .idle: break
      }
    }
    return counts
  }

  func updateAttentionFocus(_ paneID: Int?) {
    if attentionCursor?.paneID != paneID {
      attentionCursor = nil
    }
  }

  func nextAttentionID(focused: Int?) -> Int? {
    updateAttentionFocus(focused)
    let rows = attentionRows
    let order = rows.first { $0.id == focused }?.order ?? attentionCursor?.order
    if let order, let next = rows.first(where: { $0.order > order && $0.id != focused }) {
      return next.id
    }
    return rows.first { $0.id != focused }?.id
  }
}
