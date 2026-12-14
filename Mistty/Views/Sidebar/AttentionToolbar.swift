import SwiftUI

struct AttentionToolbar: View {
  let counts: AttentionCounts
  let shortcuts: ShortcutsConfig
  var dispatch: (WindowCommand) -> Void

  nonisolated static func visible(enabled: Bool, tracked: Int, pending: Int) -> Bool {
    enabled && (tracked > 0 || pending > 0)
  }

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      ViewThatFits(in: .horizontal) {
        controls(showHints: true)
        controls(showHints: false)
      }
      .font(.caption)
      .padding(.horizontal, 12)
      .padding(.vertical, 5)
    }
    .background(.bar)
  }

  private func controls(showHints: Bool) -> some View {
    HStack(spacing: 8) {
      Text("\(counts.waiting) waiting · \(counts.running) running · \(counts.completed) completed")
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize(horizontal: showHints, vertical: false)
      Spacer(minLength: 0)
      actionButton("Switch", shortcut: .sessionManager, command: .sessionManager, showHint: showHints)
      actionButton("Review", shortcut: .nextAttention, command: .nextAttention, showHint: showHints)
    }
  }

  private func actionButton(
    _ title: String, shortcut: ShortcutAction, command: WindowCommand, showHint: Bool
  ) -> some View {
    Button {
      dispatch(command)
    } label: {
      HStack(spacing: 4) {
        if showHint, let chord = shortcuts.primary(for: shortcut) {
          Text(Self.shortcutHint(chord))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        Text(title)
      }
      .fixedSize()
    }
    .buttonStyle(.borderless)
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
