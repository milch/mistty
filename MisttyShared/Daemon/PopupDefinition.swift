import Foundation
import TOMLKit

/// Where a popup pane's initial working directory comes from. `.activePane`
/// preserves the behavior popups have always had; `.session` matches the
/// session's original `cwd`; `.home` opens in `~`, handy for popups that
/// shouldn't carry project context.
package enum PopupCwdSource: String, Codable, Sendable, Equatable, CaseIterable {
  case session
  case activePane = "active_pane"
  case home
}

package struct PopupDefinition: Sendable, Equatable {
  package var name: String
  package var command: String
  /// Raw user-typed shortcut string (e.g. "cmd+shift+x" or empty/nil).
  /// Preserved verbatim for round-trip via `MisttyConfig.save()` and the
  /// Settings text-field binding. Parse failures here are non-fatal: the
  /// popup keeps its raw text but `shortcutChord` is nil so it just won't
  /// bind a chord.
  package var shortcutRaw: String?
  package var width: Double
  package var height: Double
  package var closeOnExit: Bool
  package var cwdSource: PopupCwdSource
  /// When true (default), Mistty wraps the command in `sh -c '…'` before
  /// handing it to ghostty so multi-statement lines (`cd /foo && nvim`)
  /// survive ghostty's `exec -l {cmd}` step. Set to false if you're already
  /// invoking your own shell (`zsh -c '…'`, `fish -c '…'`, etc.) and don't
  /// want Mistty double-wrapping.
  package var shellWrap: Bool

  package init(
    name: String,
    command: String,
    shortcut: String? = nil,
    width: Double = 0.8,
    height: Double = 0.8,
    closeOnExit: Bool = true,
    cwdSource: PopupCwdSource = .activePane,
    shellWrap: Bool = true
  ) {
    self.name = name
    self.command = command
    self.shortcutRaw = shortcut
    self.width = width
    self.height = height
    self.closeOnExit = closeOnExit
    self.cwdSource = cwdSource
    self.shellWrap = shellWrap
  }
}

extension PopupDefinition: Codable {
  enum CodingKeys: String, CodingKey {
    case name, command, width, height, closeOnExit, cwdSource, shellWrap
    case shortcut       // canonical key on disk; maps to shortcutRaw in memory
  }

  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    command = try c.decode(String.self, forKey: .command)
    shortcutRaw = try c.decodeIfPresent(String.self, forKey: .shortcut)
    width = try c.decode(Double.self, forKey: .width)
    height = try c.decode(Double.self, forKey: .height)
    closeOnExit = try c.decode(Bool.self, forKey: .closeOnExit)
    cwdSource = try c.decode(PopupCwdSource.self, forKey: .cwdSource)
    shellWrap = try c.decode(Bool.self, forKey: .shellWrap)
  }

  package func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(name, forKey: .name)
    try c.encode(command, forKey: .command)
    try c.encodeIfPresent(shortcutRaw, forKey: .shortcut)
    try c.encode(width, forKey: .width)
    try c.encode(height, forKey: .height)
    try c.encode(closeOnExit, forKey: .closeOnExit)
    try c.encode(cwdSource, forKey: .cwdSource)
    try c.encode(shellWrap, forKey: .shellWrap)
  }
}

extension PopupDefinition {
  package var launchCommand: String { shellWrap ? Self.wrapPopupCommand(command) : command }

  package static func wrapPopupCommand(_ cmd: String) -> String {
    let escaped = cmd.replacingOccurrences(of: "'", with: "'\\''")
    return "sh -c '\(escaped)'"
  }
}

package struct DaemonConfig: Sendable {
  package var popups: [PopupDefinition] = []
  package var notifications = true
  package var terminal = TerminalPolicy()
  private var appearanceColors: (light: TerminalColors, dark: TerminalColors)?

  package init() {}

  @discardableResult
  package mutating func refreshAppearance() -> Bool {
    guard let appearanceColors else { return false }
    let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    let colors = dark ? appearanceColors.dark : appearanceColors.light
    guard terminal.colors != colors else { return false }
    terminal.colors = colors
    return true
  }

  package init(home: URL, bundleURL: URL? = nil) throws {
    let directory = home.appendingPathComponent(".config/mistty")
    func read(_ name: String) throws -> String? {
      do { return try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) }
      catch CocoaError.fileReadNoSuchFile { return nil }
    }
    let table = try read("config.toml").map { try TOMLTable(string: $0) }
    let launch = try LaunchConfig(ghostty: read("ghostty.conf"), table: table, home: home, bundleURL: bundleURL)
    terminal = launch.terminal
    appearanceColors = launch.appearanceColors
    refreshAppearance()
    if let table {
      popups = PopupDefinition.parse(table)
      notifications = table["notifications"]?.table?["enabled"]?.bool ?? true
    }
  }
}

extension PopupDefinition {
  package static func parse(_ table: TOMLTable) -> [PopupDefinition] {
    guard let popupArray = table["popup"]?.array else { return [] }
    return popupArray.compactMap { entry -> PopupDefinition? in
      guard let t = entry.table else { return nil }
      let cwdSource = (t["cwd"]?.string).flatMap(PopupCwdSource.init(rawValue:))
        ?? .activePane
      return PopupDefinition(
        name: t["name"]?.string ?? "",
        command: t["command"]?.string ?? "",
        shortcut: t["shortcut"]?.string,
        width: max(0.1, min(1.0, t["width"]?.double ?? 0.8)),
        height: max(0.1, min(1.0, t["height"]?.double ?? 0.8)),
        closeOnExit: t["close_on_exit"]?.bool ?? true,
        cwdSource: cwdSource,
        shellWrap: t["shell_wrap"]?.bool ?? true
      )
    }
  }
}
