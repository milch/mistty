internal import GhosttyVt

public enum VTVersion {
    public static func check() -> Bool {
        var terminal: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &terminal, 80, 24) == GHOSTTY_SUCCESS,
              let terminal else { return false }
        ghostty_terminal_free(terminal)
        return true
    }
}
