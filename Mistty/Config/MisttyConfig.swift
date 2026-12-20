import AppKit
import Foundation
import MisttyShared
import SwiftUI
import TOMLKit

/// How OSC-52 clipboard *reads* from a program in a pane are handled. Cmd+V
/// paste is always allowed and unaffected by this.
enum ClipboardReadMode: String, Sendable, Equatable {
  case allow
  case prompt
  case deny
}

/// A per-process override for OSC-52 clipboard reads, keyed on the local
/// foreground executable basename (e.g. "nvim"). Mirrors `SSHHostOverride`.
struct ClipboardProcessRule: Sendable, Equatable {
  var name: String
  var mode: ClipboardReadMode
}

struct SSHHostOverride: Sendable, Equatable {
  var hostname: String?
  var regex: String?
  var command: String

  func matches(_ host: String) -> Bool {
    if let hostname { return hostname == host }
    if let regex, let re = try? Regex(regex) {
      return host.wholeMatch(of: re) != nil
    }
    return false
  }
}

struct SSHConfig: Sendable, Equatable {
  var defaultCommand: String = "ssh"
  var hosts: [SSHHostOverride] = []

  func resolveCommand(for host: String) -> String {
    for override in hosts {
      if override.matches(host) { return override.command }
    }
    return defaultCommand
  }
}

struct CopyModeHintsConfig: Sendable, Equatable {
  var alphabet: String = "asdfghjkl"
  /// Which action uppercase letters trigger. Lowercase default is the other.
  var uppercaseAction: HintAction = .open
}

/// Desktop-notification settings. `enabled` is the master switch (default
/// `true`). `explicitlyEnabled` is `true` only when the user literally wrote
/// `enabled = true` in `[notifications]` — it drives the eager
/// authorization request at launch (see `NotificationService`).
struct NotificationsConfig: Sendable, Equatable {
  var enabled: Bool = true
  var explicitlyEnabled: Bool = false
}

enum TabBarMode: String, Sendable, Equatable, CaseIterable {
  case always = "always"
  case never = "never"
  case whenSidebarHidden = "when_sidebar_hidden"
  case whenSidebarHiddenAndMultipleTabs = "when_sidebar_hidden_and_multiple_tabs"
  case whenMultipleTabs = "when_multiple_tabs"

  func shouldShow(sidebarVisible: Bool, tabCount: Int) -> Bool {
    switch self {
    case .always: return true
    case .never: return false
    case .whenSidebarHidden: return !sidebarVisible
    case .whenSidebarHiddenAndMultipleTabs: return !sidebarVisible && tabCount > 1
    case .whenMultipleTabs: return tabCount > 1
    }
  }
}

/// Per-window user override for tab-bar visibility, independent of `TabBarMode`.
/// Toggled via the "Toggle Tab Bar" menu command.
enum TabBarVisibilityOverride: String, Sendable, Equatable, CaseIterable {
  case auto = "auto"
  case hidden = "hidden"
  case visible = "visible"

  /// Whether the tab bar should render, given what the user's config mode would show.
  func effectiveShow(configuredShow: Bool) -> Bool {
    switch self {
    case .auto: return configuredShow
    case .hidden: return false
    case .visible: return true
    }
  }

  /// Next override after a user toggle:
  /// - From `.auto`, flip to the opposite of whatever the config rule shows.
  /// - From `.hidden`/`.visible`, return to `.auto` so the user can pop the
  ///   override without having to know its current direction.
  func toggled(configuredShow: Bool) -> TabBarVisibilityOverride {
    switch self {
    case .auto:
      return configuredShow ? .hidden : .visible
    case .hidden, .visible:
      return .auto
    }
  }
}

enum TitleBarStyle: String, Sendable, Equatable, CaseIterable {
  case always = "always"
  case hiddenWithLights = "hidden_with_lights"
  case hiddenNoLights = "hidden_no_lights"

  var hasTrafficLights: Bool {
    switch self {
    case .always: return false  // lights are inside the title bar, not over content
    case .hiddenWithLights: return true
    case .hiddenNoLights: return false
    }
  }

  var contentExtendsUnderTitleBar: Bool {
    self != .always
  }

  var shouldHideWindowButtons: Bool {
    self == .hiddenNoLights
  }
}

struct ToolbarConfig: Sendable, Equatable {
  var show = true
}

struct UIConfig: Sendable, Equatable {
  var tabBarMode: TabBarMode = .whenMultipleTabs
  var titleBarStyle: TitleBarStyle = .hiddenWithLights
  var toolbar = ToolbarConfig()
  /// Horizontal padding inside the ghostty terminal surface. `[left]` applies
  /// symmetrically; `[left, right]` splits. Maps to ghostty `window-padding-x`.
  var contentPaddingX: [Int]? = nil
  /// Vertical padding inside the ghostty terminal surface. `[top]` applies
  /// symmetrically; `[top, bottom]` splits. Maps to ghostty `window-padding-y`.
  var contentPaddingY: [Int]? = nil
  /// Whether ghostty distributes unused pixels as padding. Maps to
  /// ghostty `window-padding-balance`.
  var contentPaddingBalance: Bool? = nil

  /// Hex string (`#rrggbb` or `#rrggbbaa`) for the border between split panes.
  /// When nil, the system `NSColor.separatorColor` is used.
  var paneBorderColorHex: String? = nil
  /// Width of the border between split panes, in points.
  var paneBorderWidth: Int = 1

  /// Resolved border color between panes, with system-default fallback.
  var paneBorderColor: Color {
    if let hex = paneBorderColorHex, let color = HexColor.parse(hex) {
      return color
    }
    return Color(NSColor.separatorColor)
  }

  /// Ghostty-format config lines for the padding keys that the user has set.
  /// Suitable for writing to a temp file that `ghostty_config_load_file` reads.
  var ghosttyPaddingConfigLines: [String] {
    var lines: [String] = []
    if let xs = contentPaddingX {
      lines.append("window-padding-x = \(xs.map(String.init).joined(separator: ","))")
    }
    if let ys = contentPaddingY {
      lines.append("window-padding-y = \(ys.map(String.init).joined(separator: ","))")
    }
    if let balance = contentPaddingBalance {
      lines.append("window-padding-balance = \(balance)")
    }
    return lines
  }
}

struct IntegrationConfig: Sendable, Equatable {
  var claude = true
  var codex = true

  func shimDirectories(in resources: URL) -> [String] {
    let shims = resources.appendingPathComponent("shims")
    var directories: [String] = []
    if claude { directories.append(shims.appendingPathComponent("claude").path) }
    if codex { directories.append(shims.appendingPathComponent("codex").path) }
    return directories
  }
}

struct MisttyConfig: Sendable, Equatable {
  /// UI-visible fallback values for the top-level ghostty passthrough keys
  /// when the user hasn't set them. Used by `SettingsView` to populate
  /// steppers / pickers; NOT emitted to ghostty on their own.
  static let defaultFontSize: Int = 13
  static let defaultFontFamily: String = ""
  static let defaultCursorStyle: String = "block"
  static let defaultScrollbackLines: Int = 10_000

  /// When non-nil these are forwarded to ghostty. A nil value means "use
  /// whatever ghostty's own default is" — which is crucially different from
  /// "equal to Mistty's display default", so that a user who explicitly
  /// writes `font_family = "monospace"` in `config.toml` still gets that
  /// exact value passed through instead of being silently swallowed.
  var fontSize: Int? = nil
  var fontFamily: String? = nil
  var cursorStyle: String? = nil
  var scrollbackLines: Int? = nil

  var sidebarVisible: Bool = true
  var popups: [PopupDefinition] = []
  var ssh: SSHConfig = SSHConfig()
  /// Minimum rows of context kept visible above/below the copy-mode cursor
  /// during vim-style j/k motions. 0 disables the behavior (cursor can reach
  /// the viewport edge), matching the historical default. Mirrors vim's
  /// `scrolloff` option.
  var copyModeScrolloff: Int = 0
  var copyModeHints: CopyModeHintsConfig = CopyModeHintsConfig()
  var ui: UIConfig = UIConfig()
  var shortcuts: ShortcutsConfig = .default
  var ghostty: GhosttyPassthroughConfig = GhosttyPassthroughConfig()
  var restore: RestoreConfig = RestoreConfig()
  var notifications: NotificationsConfig = NotificationsConfig()
  var integrations = IntegrationConfig()

  /// Absolute path to the `zoxide` binary. When set, `ZoxideService` uses
  /// this directly instead of probing common install locations or spawning
  /// a login shell to resolve the path. Leading `~` is expanded.
  var zoxidePath: String? = nil

  /// Writes diagnostic logs to `~/Library/Logs/Mistty/mistty-debug.log` when
  /// on. Intended for debugging intermittent bugs (tracked-window drift,
  /// focus loss, etc.). Off by default; has measurable-but-small overhead
  /// because logs go through a file handle per write.
  var debugLogging: Bool = false

  /// Global policy for program-initiated OSC-52 clipboard *reads*. `prompt`
  /// (default) asks per requesting process; `allow`/`deny` decide silently.
  /// Per-process rules (`clipboardProcessRules`) and in-memory session
  /// overrides take precedence. Does NOT affect Cmd+V paste.
  var clipboardRead: ClipboardReadMode = .prompt

  /// Per-process OSC-52 read overrides, first exact-name match wins. Written
  /// by the permission prompt's "always" choices; hand-editable.
  var clipboardProcessRules: [ClipboardProcessRule] = []

  /// Multiplier applied to precision (trackpad / Magic Mouse) scroll deltas
  /// before they reach libghostty. 1.0 = raw macOS deltas (too fast in
  /// practice); 2.0 matches ghostty's own AppKit default feel. Mouse-wheel
  /// (non-precision) speed is unaffected — tune via
  /// `[ghostty] mouse-scroll-multiplier` if needed.
  var scrollMultiplier: Double = 2.0

  /// Values to show in Settings UI / Stepper bindings. Read-only surface over
  /// the optional storage.
  var resolvedFontSize: Int { fontSize ?? Self.defaultFontSize }
  var resolvedFontFamily: String { fontFamily ?? Self.defaultFontFamily }
  var resolvedCursorStyle: String { cursorStyle ?? Self.defaultCursorStyle }
  var resolvedScrollbackLines: Int { scrollbackLines ?? Self.defaultScrollbackLines }

  /// The per-process rule mode for `executable`, or nil if none matches.
  /// First exact-name match wins (mirrors `SSHConfig.resolveCommand`).
  func clipboardProcessRule(for executable: String) -> ClipboardReadMode? {
    clipboardProcessRules.first { $0.name == executable }?.mode
  }

  /// A copy with the rule for `name` upserted (replace existing by name,
  /// else append). Used to persist an "always" prompt choice.
  func settingClipboardProcessRule(name: String, mode: ClipboardReadMode) -> MisttyConfig {
    var copy = self
    if let idx = copy.clipboardProcessRules.firstIndex(where: { $0.name == name }) {
      copy.clipboardProcessRules[idx].mode = mode
    } else {
      copy.clipboardProcessRules.append(ClipboardProcessRule(name: name, mode: mode))
    }
    return copy
  }

  /// Rendered ghostty config lines assembled via the shared resolver.
  /// Top-level font/cursor first, then `[ghostty]` passthrough, then
  /// `[ui].content_padding_*` — later lines override earlier ones.
  var ghosttyConfigLines: [String] {
    var resolved = GhosttyResolvedConfig()
    resolved.fontSize = fontSize
    resolved.fontFamily = fontFamily
    resolved.cursorStyle = cursorStyle
    resolved.scrollbackLines = scrollbackLines
    resolved.passthrough = ghostty
    resolved.contentPaddingX = ui.contentPaddingX
    resolved.contentPaddingY = ui.contentPaddingY
    resolved.contentPaddingBalance = ui.contentPaddingBalance
    return resolved.configLines
  }

  static let `default` = MisttyConfig()

  static func parse(_ toml: String) throws -> MisttyConfig {
    let table = try TOMLTable(string: toml)
    var config = MisttyConfig()
    if let size = table["font_size"]?.int { config.fontSize = size }
    if let family = table["font_family"]?.string { config.fontFamily = family }
    if let cursor = table["cursor_style"]?.string { config.cursorStyle = cursor }
    if let scrollback = table["scrollback_lines"]?.int { config.scrollbackLines = scrollback }
    if let sidebar = table["sidebar_visible"]?.bool { config.sidebarVisible = sidebar }
    if let path = table["zoxide_path"]?.string {
      let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
      config.zoxidePath = trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath
    }
    if let debug = table["debug_logging"]?.bool { config.debugLogging = debug }
    // Prefer the mode string; tolerate the legacy bool (true→allow, false→deny);
    // unrecognized values keep the .prompt default.
    if let mode = table["allow_clipboard_read"]?.string {
      config.clipboardRead = ClipboardReadMode(rawValue: mode) ?? .prompt
    } else if let legacy = table["allow_clipboard_read"]?.bool {
      config.clipboardRead = legacy ? .allow : .deny
    }
    if let mult = table["scroll_multiplier"]?.double, mult > 0 {
      config.scrollMultiplier = mult
    } else if let mult = table["scroll_multiplier"]?.int, mult > 0 {
      config.scrollMultiplier = Double(mult)
    }
    if let popupArray = table["popup"]?.array {
      config.popups = popupArray.compactMap { entry -> PopupDefinition? in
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
    if let sshTable = table["ssh"]?.table {
      if let defaultCmd = sshTable["default_command"]?.string {
        config.ssh.defaultCommand = defaultCmd
      }
      if let hostArray = sshTable["host"]?.array {
        config.ssh.hosts = hostArray.compactMap { entry -> SSHHostOverride? in
          guard let t = entry.table else { return nil }
          return SSHHostOverride(
            hostname: t["hostname"]?.string,
            regex: t["regex"]?.string,
            command: t["command"]?.string ?? config.ssh.defaultCommand
          )
        }
      }
    }
    if let copyMode = table["copy_mode"]?.table {
      if let scroll = copyMode["scrolloff"]?.int, scroll >= 0 {
        config.copyModeScrolloff = scroll
      }
      if let hints = copyMode["hints"]?.table {
        if let alpha = hints["alphabet"]?.string, !alpha.isEmpty {
          config.copyModeHints.alphabet = alpha
        }
        if let ua = hints["uppercase_action"]?.string {
          switch ua {
          case "open": config.copyModeHints.uppercaseAction = .open
          case "copy": config.copyModeHints.uppercaseAction = .copy
          case "cursor": config.copyModeHints.uppercaseAction = .cursor
          default: break
          }
        }
      }
    }
    if let clipboard = table["clipboard"]?.table,
      let processArray = clipboard["process"]?.array
    {
      config.clipboardProcessRules = processArray.compactMap { entry -> ClipboardProcessRule? in
        guard let t = entry.table,
          let name = t["name"]?.string,
          let modeStr = t["allow_clipboard_read"]?.string,
          let mode = ClipboardReadMode(rawValue: modeStr)
        else { return nil }
        return ClipboardProcessRule(name: name, mode: mode)
      }
    }
    if let uiTable = table["ui"]?.table {
      if let mode = uiTable["tab_bar_mode"]?.string,
         let parsed = TabBarMode(rawValue: mode) {
        config.ui.tabBarMode = parsed
      }
      if let style = uiTable["title_bar_style"]?.string,
         let parsed = TitleBarStyle(rawValue: style) {
        config.ui.titleBarStyle = parsed
      }
      if let show = uiTable["toolbar"]?.table?["show"]?.bool {
        config.ui.toolbar.show = show
      }
      config.ui.contentPaddingX = parsePadding(uiTable["content_padding_x"])
      config.ui.contentPaddingY = parsePadding(uiTable["content_padding_y"])
      if let balance = uiTable["content_padding_balance"]?.bool {
        config.ui.contentPaddingBalance = balance
      }
      if let hex = uiTable["pane_border_color"]?.string,
         HexColor.isValid(hex) {
        config.ui.paneBorderColorHex = hex
      }
      if let w = uiTable["pane_border_width"]?.int, w >= 0 {
        config.ui.paneBorderWidth = w
      }
    }
    if let shortcutsTable = table["shortcuts"]?.table {
      config.shortcuts = try ShortcutsConfig.parse(shortcutsTable)
    }
    if let ghosttyTable = table["ghostty"]?.table {
      config.ghostty = GhosttyPassthroughConfig.parse(ghosttyTable)
    }
    config.restore.programResume = table["restore"]?.table?["program-resume"]?.bool ?? true
    if let restoreTable = table["restore"]?.table,
       let commandArray = restoreTable["command"]?.array {
      config.restore.commands = commandArray.compactMap { entry -> RestoreCommandRule? in
        guard let t = entry.table,
              let match = t["match"]?.string, !match.isEmpty
        else { return nil }
        // Coerce non-string scalar values so users can write
        // `env = { PORT = 8080, DEBUG = true }` without surprise-dropping
        // them. Tables/arrays are skipped (env values are always scalars).
        let env: [String: String] = t["env"]?.table?.reduce(into: [:]) { acc, pair in
          if let v = pair.1.string { acc[pair.0] = v }
          else if let v = pair.1.int { acc[pair.0] = String(v) }
          else if let v = pair.1.double { acc[pair.0] = String(v) }
          else if let v = pair.1.bool { acc[pair.0] = v ? "true" : "false" }
        } ?? [:]
        return RestoreCommandRule(
          match: match,
          strategy: t["strategy"]?.string,
          env: env
        )
      }
    }
    if let integrations = table["integrations"]?.table {
      if let claude = integrations["claude"]?.bool { config.integrations.claude = claude }
      if let codex = integrations["codex"]?.bool { config.integrations.codex = codex }
    }
    if let notifTable = table["notifications"]?.table {
      if let enabled = notifTable["enabled"]?.bool {
        config.notifications.enabled = enabled
        config.notifications.explicitlyEnabled = enabled
      }
    }
    return config
  }

  /// Serialize `[4]` as `4` and `[4, 2]` as `[4, 2]` for round-trip symmetry.
  private func formatPadding(_ values: [Int]) -> String {
    if values.count == 1 { return "\(values[0])" }
    return "[" + values.map(String.init).joined(separator: ", ") + "]"
  }

  /// Accepts `4` (int) or `[4, 2]` (array) and returns a non-empty `[Int]`.
  private static func parsePadding(_ value: TOMLValueConvertible?) -> [Int]? {
    if let single = value?.int { return [single] }
    if let arr = value?.array {
      let ints = arr.compactMap { $0.int }
      return ints.isEmpty ? nil : ints
    }
    return nil
  }

  static var configURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/mistty/config.toml")
  }

  /// Load and parse `config.toml`. Returns Mistty defaults when the file is
  /// missing or empty; throws when the file exists but is malformed so that
  /// the caller can surface the error to the user instead of silently
  /// swallowing it.
  static func loadThrowing(from url: URL = configURL) throws -> MisttyConfig {
    guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
      return .default
    }
    return try parse(contents)
  }

  /// Mutable cache of the parsed config. Initialized on first read; swapped
  /// by `reload()`. All consumers should read this (or call `load()`).
  ///
  /// Threading: writes go through `reload()`, which is always invoked from
  /// the main thread (menu action, Settings save, or IPC dispatch to
  /// `@MainActor`). Reads are unrestricted because `MisttyConfig` is a
  /// value type — readers see either the old or new snapshot, never a
  /// torn one.
  nonisolated(unsafe) static var current: MisttyConfig = {
    do {
      return try loadThrowing()
    } catch {
      lastParseError = error
      return .default
    }
  }()

  /// Most-recent parse error, set by the `current` initializer or by a
  /// failed `reload()` (in which case `current` is left unchanged).
  nonisolated(unsafe) static var lastParseError: Error? = nil

  /// Convenience accessor for code that doesn't care about the parse error
  /// surface. Returns `current`.
  static func load() -> MisttyConfig { current }

  /// Re-parse the config file from disk and atomically swap `current`. On
  /// success posts `.misttyConfigDidReload` and returns the new value. On
  /// parse error throws (and leaves `current` unchanged).
  @discardableResult
  static func reload(from url: URL = configURL) throws -> MisttyConfig {
    do {
      let new = try loadThrowing(from: url)
      current = new
      lastParseError = nil
      NotificationCenter.default.post(name: .misttyConfigDidReload, object: nil)
      return new
    } catch {
      lastParseError = error
      throw error
    }
  }

  /// Escape a string for safe TOML serialization.
  private func tomlEscape(_ value: String) -> String {
    value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
  }

  /// Emit a key as a TOML bare key when it matches `[A-Za-z0-9_-]+`; quote
  /// it otherwise. Env var names are bare-safe in practice, but non-POSIX
  /// keys with dots/spaces would need quoting.
  private func tomlKey(_ key: String) -> String {
    let isBare = !key.isEmpty && key.allSatisfy {
      $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-"
    }
    return isBare ? key : "\"\(tomlEscape(key))\""
  }

  /// Emit a passthrough value using its recorded TOML kind so the file
  /// round-trips without coercion: `term = "true"` stays a string,
  /// `background-opacity = 0.95` stays a float, etc.
  private func formatPassthroughValue(_ entry: GhosttyPassthroughEntry) -> String {
    switch entry.kind {
    case .bool, .int, .double: return entry.value
    case .string: return "\"\(tomlEscape(entry.value))\""
    }
  }

  /// Canonical textual form of a modifier set, mirroring `Chord.toString()`'s
  /// cmd → shift → opt → ctrl ordering so saved shortcut blocks stay stable.
  private func modifierString(_ flags: NSEvent.ModifierFlags) -> String {
    var parts: [String] = []
    if flags.contains(.command) { parts.append("cmd") }
    if flags.contains(.shift)   { parts.append("shift") }
    if flags.contains(.option)  { parts.append("opt") }
    if flags.contains(.control) { parts.append("ctrl") }
    return parts.joined(separator: "+")
  }

  // TODO: `save()` serializes known fields but drops comments and any keys
  // Mistty hasn't modelled (unknown top-level entries, custom sections).
  // Fine today because only `SettingsView` calls this, but worth replacing
  // with a CST-preserving TOML edit (or scoping the writes to only the keys
  // that changed) before we ship more config surface.
  func save(to url: URL = configURL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )

    var lines: [String] = []
    if let size = fontSize { lines.append("font_size = \(size)") }
    if let family = fontFamily {
      lines.append("font_family = \"\(tomlEscape(family))\"")
    }
    if let cursor = cursorStyle {
      lines.append("cursor_style = \"\(tomlEscape(cursor))\"")
    }
    if let scrollback = scrollbackLines {
      lines.append("scrollback_lines = \(scrollback)")
    }
    lines.append("sidebar_visible = \(sidebarVisible)")
    if debugLogging {
      lines.append("debug_logging = true")
    }
    if clipboardRead != MisttyConfig().clipboardRead {
      lines.append("allow_clipboard_read = \"\(clipboardRead.rawValue)\"")
    }
    if scrollMultiplier != MisttyConfig().scrollMultiplier {
      lines.append("scroll_multiplier = \(scrollMultiplier)")
    }
    for popup in popups {
      lines.append("")
      lines.append("[[popup]]")
      lines.append("name = \"\(tomlEscape(popup.name))\"")
      lines.append("command = \"\(tomlEscape(popup.command))\"")
      if let raw = popup.shortcutRaw, !raw.isEmpty {
        lines.append("shortcut = \"\(tomlEscape(raw))\"")
      }
      lines.append("width = \(popup.width)")
      lines.append("height = \(popup.height)")
      lines.append("close_on_exit = \(popup.closeOnExit)")
      if popup.cwdSource != .activePane {
        lines.append("cwd = \"\(popup.cwdSource.rawValue)\"")
      }
      if !popup.shellWrap {
        lines.append("shell_wrap = false")
      }
    }
    if ssh.defaultCommand != "ssh" || !ssh.hosts.isEmpty {
      lines.append("")
      lines.append("[ssh]")
      lines.append("default_command = \"\(tomlEscape(ssh.defaultCommand))\"")
      for host in ssh.hosts {
        lines.append("")
        lines.append("[[ssh.host]]")
        if let hostname = host.hostname {
          lines.append("hostname = \"\(tomlEscape(hostname))\"")
        }
        if let regex = host.regex {
          lines.append("regex = \"\(tomlEscape(regex))\"")
        }
        lines.append("command = \"\(tomlEscape(host.command))\"")
      }
    }
    if !clipboardProcessRules.isEmpty {
      for rule in clipboardProcessRules {
        lines.append("")
        lines.append("[[clipboard.process]]")
        lines.append("name = \"\(tomlEscape(rule.name))\"")
        lines.append("allow_clipboard_read = \"\(rule.mode.rawValue)\"")
      }
    }
    if copyModeScrolloff != 0 {
      lines.append("")
      lines.append("[copy_mode]")
      lines.append("scrolloff = \(copyModeScrolloff)")
    }
    if copyModeHints != CopyModeHintsConfig() {
      lines.append("")
      lines.append("[copy_mode.hints]")
      lines.append("alphabet = \"\(tomlEscape(copyModeHints.alphabet))\"")
      let ua: String
      switch copyModeHints.uppercaseAction {
      case .open: ua = "open"
      case .copy: ua = "copy"
      case .cursor: ua = "cursor"
      }
      lines.append("uppercase_action = \"\(ua)\"")
    }
    if ui != UIConfig() {
      var uiLines: [String] = []
      if ui.tabBarMode != UIConfig().tabBarMode {
        uiLines.append("tab_bar_mode = \"\(ui.tabBarMode.rawValue)\"")
      }
      if ui.titleBarStyle != UIConfig().titleBarStyle {
        uiLines.append("title_bar_style = \"\(ui.titleBarStyle.rawValue)\"")
      }
      if let xs = ui.contentPaddingX {
        uiLines.append("content_padding_x = \(formatPadding(xs))")
      }
      if let ys = ui.contentPaddingY {
        uiLines.append("content_padding_y = \(formatPadding(ys))")
      }
      if let balance = ui.contentPaddingBalance {
        uiLines.append("content_padding_balance = \(balance)")
      }
      if let hex = ui.paneBorderColorHex {
        uiLines.append("pane_border_color = \"\(hex)\"")
      }
      if ui.paneBorderWidth != UIConfig().paneBorderWidth {
        uiLines.append("pane_border_width = \(ui.paneBorderWidth)")
      }
      if !uiLines.isEmpty {
        lines.append("")
        lines.append("[ui]")
        lines.append(contentsOf: uiLines)
      }
      if ui.toolbar != ToolbarConfig() {
        lines.append("")
        lines.append("[ui.toolbar]")
        lines.append("show = \(ui.toolbar.show)")
      }
    }
    // Re-emits an explicit `enabled = true` (not only `false`) so the user's
    // opt-in survives save→load; `parse` re-derives `explicitlyEnabled`.
    if notifications != NotificationsConfig() {
      lines.append("")
      lines.append("[notifications]")
      lines.append("enabled = \(notifications.enabled)")
    }
    if integrations != IntegrationConfig() {
      lines.append("")
      lines.append("[integrations]")
      lines.append("claude = \(integrations.claude)")
      lines.append("codex = \(integrations.codex)")
    }
    let defaultBindings = ShortcutAction.defaults
    let userBindings = shortcuts.bindings
    var shortcutLines: [String] = []
    for action in ShortcutAction.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
      let resolved = userBindings[action] ?? []
      let defaultChords = defaultBindings[action] ?? []
      guard resolved != defaultChords else { continue }
      if resolved.isEmpty {
        shortcutLines.append("\(action.rawValue) = \"\"")
      } else if resolved.count == 1 {
        shortcutLines.append("\(action.rawValue) = \"\(resolved[0].toString())\"")
      } else {
        let arr = resolved.map { #""\#($0.toString())""# }.joined(separator: ", ")
        shortcutLines.append("\(action.rawValue) = [\(arr)]")
      }
    }
    let defaultTabMod: NSEvent.ModifierFlags = .command
    let defaultSessionMod: NSEvent.ModifierFlags = .control
    if shortcuts.tabIndexModifier.rawValue != defaultTabMod.rawValue {
      shortcutLines.append("focus_tab_modifier = \"\(modifierString(shortcuts.tabIndexModifier))\"")
    }
    if shortcuts.sessionIndexModifier.rawValue != defaultSessionMod.rawValue {
      shortcutLines.append(
        "focus_session_modifier = \"\(modifierString(shortcuts.sessionIndexModifier))\"")
    }
    if !shortcutLines.isEmpty {
      lines.append("")
      lines.append("[shortcuts]")
      lines.append(contentsOf: shortcutLines)
    }
    if !ghostty.entries.isEmpty {
      lines.append("")
      lines.append("[ghostty]")
      // Group entries by key in first-seen order so round-tripped arrays
      // collapse back into a single TOML list assignment.
      var order: [String] = []
      var grouped: [String: [GhosttyPassthroughEntry]] = [:]
      for e in ghostty.entries {
        if grouped[e.key] == nil { order.append(e.key) }
        grouped[e.key, default: []].append(e)
      }
      for key in order {
        let values = grouped[key] ?? []
        if values.count == 1 {
          lines.append("\(key) = \(formatPassthroughValue(values[0]))")
        } else {
          let joined = values.map(formatPassthroughValue).joined(separator: ", ")
          lines.append("\(key) = [\(joined)]")
        }
      }
    }
    if !restore.programResume {
      lines += ["", "[restore]", "program-resume = false"]
    }
    if !restore.commands.isEmpty {
      for rule in restore.commands {
        lines.append("")
        lines.append("[[restore.command]]")
        lines.append("match = \"\(tomlEscape(rule.match))\"")
        if let strategy = rule.strategy, !strategy.isEmpty {
          lines.append("strategy = \"\(tomlEscape(strategy))\"")
        }
        if !rule.env.isEmpty {
          let pairs = rule.env.keys.sorted().map { key in
            "\(tomlKey(key)) = \"\(tomlEscape(rule.env[key] ?? ""))\""
          }
          lines.append("env = { \(pairs.joined(separator: ", ")) }")
        }
      }
    }
    try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
  }
}

extension Notification.Name {
  /// Posted by `MisttyConfig.reload()` after `current` has been swapped.
  /// Listeners that hold cached values should refresh from `MisttyConfig.current`.
  static let misttyConfigDidReload = Notification.Name("misttyConfigDidReload")
}
