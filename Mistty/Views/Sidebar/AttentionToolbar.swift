import MisttyShared
import SwiftUI

struct AttentionToolbar: View {
  let counts: AttentionCounts
  let shortcuts: ShortcutsConfig
  var dispatch: (WindowCommand) -> Void

  nonisolated static func visible(enabled: Bool, tracked: Int, pending: Int) -> Bool {
    enabled && (tracked > 0 || pending > 0)
  }

  var body: some View {
    GeometryReader { geometry in
      ViewThatFits(in: .horizontal) {
        if geometry.size.width > 740 {
          controls(labels: true, hints: true)
        }
        if geometry.size.width > 590 {
          controls(labels: true, hints: false)
        }
        controls(labels: false, hints: false)
      }
      .font(.system(size: 12))
      .padding(.horizontal, geometry.size.width > 740 ? 12 : 9)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(height: 34)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
  }

  private func controls(labels: Bool, hints: Bool) -> some View {
    HStack(spacing: 8) {
      HStack(spacing: hints ? 16 : 10) {
        count(counts.waiting, "waiting", .needsInput, labels)
        count(counts.running, "running", .working, labels)
        count(counts.completed, "completed", .done, labels)
        count(counts.idle, "idle", .idle, labels)
        count(counts.notifications, counts.notifications == 1 ? "notification" : "notifications", nil, labels)
      }
      .fixedSize()
      Spacer(minLength: 0)
      HStack(spacing: labels ? 13 : 9) {
        if labels { Divider().frame(height: 16) }
        actionButton("Switch", shortcut: .sessionManager, command: .sessionManager, showHint: hints)
        actionButton("Review", shortcut: .nextAttention, command: .nextAttention, showHint: hints)
          .disabled(counts.pending == 0)
      }
      .fixedSize()
    }
  }

  @ViewBuilder
  private func count(_ number: Int, _ label: String, _ status: AgentStatus?, _ showLabel: Bool) -> some View {
    if number > 0 {
      HStack(spacing: showLabel ? 6 : 4) {
        AgentStatusIndicator(status)
        Text(number.formatted()).monospacedDigit().fontWeight(.semibold)
        if showLabel { Text(label).foregroundStyle(.secondary) }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("\(number) \(label)")
      .help("\(number) \(label)")
    }
  }

  private func actionButton(
    _ title: String, shortcut: ShortcutAction, command: WindowCommand, showHint: Bool
  ) -> some View {
    Button {
      dispatch(command)
    } label: {
      HStack(spacing: 6) {
        Text(title).fontWeight(.medium)
        if showHint, let chord = shortcuts.primary(for: shortcut) {
          Text(Self.shortcutHint(chord))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .frame(height: 18)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4))
            .overlay {
              RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.12))
            }
            .accessibilityHidden(true)
        }
      }
      .frame(minHeight: 26)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private static func shortcutHint(_ chord: Chord) -> String {
    var hint = ""
    if chord.modifiers.contains(.control) { hint += "⌃" }
    if chord.modifiers.contains(.option) { hint += "⌥" }
    if chord.modifiers.contains(.shift) { hint += "⇧" }
    if chord.modifiers.contains(.command) { hint += "⌘" }
    switch chord.key {
    case .character(let character):
      return hint + String(character).uppercased()
    case .special(let key):
      switch key {
      case .up: return hint + "↑"
      case .down: return hint + "↓"
      case .left: return hint + "←"
      case .right: return hint + "→"
      case .escape: return hint + "⎋"
      case .return: return hint + "↩"
      case .tab: return hint + "⇥"
      case .space: return hint + "Space"
      case .backspace: return hint + "⌫"
      case .home: return hint + "↖"
      case .end: return hint + "↘"
      case .pageUp: return hint + "⇞"
      case .pageDown: return hint + "⇟"
      default: return hint + key.rawValue.uppercased()
      }
    }
  }
}
