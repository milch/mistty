import MisttyShared

typealias PopupCwdSource = MisttyShared.PopupCwdSource
typealias PopupDefinition = MisttyShared.PopupDefinition

extension PopupCwdSource {
  var displayName: String {
    switch self {
    case .session: return "Session"
    case .activePane: return "Active pane"
    case .home: return "Home (~)"
    }
  }
}

extension PopupDefinition {
  /// Parsed chord, or nil if `shortcutRaw` is empty / unparseable.
  var shortcutChord: Chord? {
    guard let raw = shortcutRaw, !raw.isEmpty else { return nil }
    return Chord(raw)
  }
}
