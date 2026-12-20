import Foundation
import TOMLKit

package struct LaunchSettings: Sendable {
    package let argv: [String]
    package let cwd: URL
    package let environment: [String: String]
    package let initialBytes: Data
    package let size: GridSize
    package let waitAfterCommand: Bool

    package init(argv: [String], cwd: URL, environment: [String: String], initialBytes: Data,
                 size: GridSize, waitAfterCommand: Bool) {
        self.argv = argv
        self.cwd = cwd
        self.environment = environment
        self.initialBytes = initialBytes
        self.size = size
        self.waitAfterCommand = waitAfterCommand
    }
}

package struct IntegrationConfig: Sendable, Equatable {
    package var claude: Bool
    package var codex: Bool

    package init(claude: Bool = true, codex: Bool = true) {
        self.claude = claude
        self.codex = codex
    }

    package init(table: TOMLTable?) {
        self.init(claude: table?["claude"]?.bool ?? true, codex: table?["codex"]?.bool ?? true)
    }

    package func shimDirectories(in resources: URL) -> [String] {
        let shims = resources.appendingPathComponent("shims")
        var directories: [String] = []
        if claude { directories.append(shims.appendingPathComponent("claude").path) }
        if codex { directories.append(shims.appendingPathComponent("codex").path) }
        return directories
    }

    package func environment(pane: PaneIdentity, socket: String, resources: URL?,
                             executableDirectory: String?, inherited: [String: String]) -> [String: String] {
        var values = [
            MisttyIPC.socketPathEnvVar: socket,
            "MISTTY_PANE_ID": String(pane.id),
            "MISTTY_PANE_INSTANCE": pane.instance.uuidString,
        ]
        guard let resources else { return values }
        values["MISTTY_BIN_DIR"] = resources.appendingPathComponent("bin").path
        let all = IntegrationConfig()
        var replaced = Set(all.shimDirectories(in: resources))
        if let old = inherited["MISTTY_BIN_DIR"], old.hasPrefix("/") {
            replaced.formUnion(all.shimDirectories(in: URL(filePath: old).deletingLastPathComponent()))
        }
        let enabled = shimDirectories(in: resources).filter { FileManager.default.fileExists(atPath: $0) }
        if !enabled.isEmpty || inherited["MISTTY_SHIM_PATH"] != nil {
            values["MISTTY_SHIM_PATH"] = enabled.joined(separator: ":")
        }
        let original = (inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").components(separatedBy: ":")
        var directories = enabled + original.filter { !replaced.contains($0) }
        if original != directories {
            if let executableDirectory, !directories.contains(executableDirectory) {
                directories.append(executableDirectory)
            }
            values["PATH"] = directories.joined(separator: ":")
        }
        return values
    }
}

package struct TerminalColors: Sendable, Equatable {
    package var foreground = ""
    package var background = ""
    package var cursor = ""
    package var palette: [String] = []
    package var generate = false
    package var harmonious = false

    mutating func apply(_ key: String, _ value: String) {
        switch key {
        case "foreground": foreground = value
        case "background": background = value
        case "cursor-color": cursor = value
        case "palette":
            if value.isEmpty { palette.removeAll() } else { palette.append(value) }
        case "palette-generate": generate = value == "true"
        case "palette-harmonious": harmonious = value == "true"
        default: break
        }
    }
}

public struct TerminalPolicy: Sendable, Equatable {
    static let maximumBytes = 50_000_000
    package var clipboardReadDenied = false
    package var clipboardWriteDenied = false
    package var scrollbackBytes = maximumBytes
    package var scrollbackLines: Int?
    package var colors = TerminalColors()
    package var cursorStyle = "block"
    package var blink = true

    public init() {}
}

package struct LaunchConfig {
    package var integrations = IntegrationConfig()
    package var command: String?
    package var term = "xterm-ghostty"
    package var shellIntegration = "detect"
    package var waitAfterCommand = false
    package var overrides: [String: String] = [:]
    private var features: Set<String> = ["cursor", "path", "title"]
    package var terminal = TerminalPolicy()
    private(set) var appearanceColors: (light: TerminalColors, dark: TerminalColors)?

    package var shellFeatures: String? {
        guard !features.isEmpty else { return nil }
        return features.sorted().map { $0 == "cursor" ? "cursor:" + (terminal.blink ? "blink" : "steady") : $0 }
            .joined(separator: ",")
    }

    package init(home: URL) {
        let directory = home.appendingPathComponent(".config/mistty")
        let toml = try? String(contentsOf: directory.appendingPathComponent("config.toml"), encoding: .utf8)
        let raw = try? String(contentsOf: directory.appendingPathComponent("ghostty.conf"), encoding: .utf8)
        self.init(ghostty: raw, table: toml.flatMap { try? TOMLTable(string: $0) })
    }

    init(ghostty raw: String?, table: TOMLTable?, home: URL? = nil, bundleURL: URL? = nil) {
        let base = raw.map(Self.entries) ?? []
        let overrides = table?["ghostty"]?.table.map { GhosttyPassthroughConfig.parse($0).entries } ?? []
        if let home {
            let entries = base + overrides.map { ($0.key, $0.value) }
            let theme = entries.last { $0.0 == "theme" }?.1 ?? ""
            let windowTheme = entries.last { $0.0 == "window-theme" }?.1 ?? ""
            if !theme.isEmpty {
                func colors(dark: Bool) -> TerminalColors {
                    var colors = TerminalColors()
                    if let contents = Self.themeContents(theme, dark: dark, home: home, bundleURL: bundleURL) {
                        for (key, value) in Self.entries(contents) { colors.apply(key, value) }
                    }
                    return colors
                }
                if windowTheme != "light", windowTheme != "dark", theme.contains(",") {
                    var light = colors(dark: false)
                    var dark = colors(dark: true)
                    for (key, value) in entries {
                        light.apply(key, value)
                        dark.apply(key, value)
                    }
                    appearanceColors = (light, dark)
                } else {
                    terminal.colors = colors(dark: windowTheme == "dark")
                }
            }
        }
        for (key, value) in base { apply(key, value) }
        if let table {
            if let style = table["cursor_style"]?.string, !style.isEmpty { terminal.cursorStyle = style }
            if let lines = table["scrollback_lines"]?.int, lines >= 0 {
                if lines == 0 { terminal.scrollbackBytes = 0 }
                else { terminal.scrollbackLines = lines }
            }
            integrations = IntegrationConfig(table: table["integrations"]?.table)
            for entry in overrides { apply(entry.key, entry.value) }
        }
    }

    private static func themeContents(_ name: String, dark: Bool, home: URL, bundleURL: URL?) -> String? {
        let prefix = dark ? "dark:" : "light:"
        let pair = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let selected = pair.first { $0.hasPrefix(prefix) }
            .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) } ?? name
        let urls: [URL]
        if selected.hasPrefix("/") { urls = [URL(filePath: selected)] }
        else if selected.hasPrefix("~/") { urls = [home.appendingPathComponent(String(selected.dropFirst(2)))] }
        else {
            guard !selected.isEmpty, !selected.contains("/") else { return nil }
            urls = [home.appendingPathComponent(".config/ghostty/themes"),
                    bundleURL?.appendingPathComponent("Contents/Resources/ghostty/themes")]
                .compactMap { $0?.appendingPathComponent(selected) }
        }
        for url in urls {
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size <= 1_048_576 else { continue }
            if let contents = try? String(contentsOf: url, encoding: .utf8) { return contents }
        }
        return nil
    }

    private static func entries(_ raw: String) -> [(String, String)] {
        return raw.split(whereSeparator: \.isNewline).compactMap { line in
            guard let i = line.firstIndex(of: "=") else { return nil }
            let key = line[..<i].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" {
                value.removeFirst()
                value.removeLast()
            }
            return (key, value)
        }
    }

    private mutating func apply(_ key: String, _ value: String) {
        switch key {
        case "clipboard-read": terminal.clipboardReadDenied = value == "deny"
        case "clipboard-write": terminal.clipboardWriteDenied = value == "deny"
        case "command": command = value.isEmpty ? nil : value
        case "term": term = value.isEmpty ? "xterm-ghostty" : value
        case "wait-after-command": waitAfterCommand = value == "true"
        case "cursor-style-blink": terminal.blink = value != "false"
        case "cursor-style": terminal.cursorStyle = value
        case "scrollback-limit", "scrollback-limit-bytes":
            if let bytes = Int(value), bytes >= 0 { terminal.scrollbackBytes = min(bytes, TerminalPolicy.maximumBytes) }
            else if value == "unlimited" || value.isEmpty { terminal.scrollbackBytes = TerminalPolicy.maximumBytes }
        case "scrollback-limit-lines":
            if let lines = Int(value), lines >= 0 { terminal.scrollbackLines = lines }
            else if value == "unlimited" || value.isEmpty { terminal.scrollbackLines = nil }
        case "shell-integration": shellIntegration = value
        case "shell-integration-features":
            for part in value.split(separator: ",") {
                let flag = part.trimmingCharacters(in: .whitespaces)
                if flag.hasPrefix("no-") { features.remove(String(flag.dropFirst(3))) }
                else { features.insert(flag) }
            }
        case "env":
            if value.isEmpty { overrides.removeAll() }
            guard let i = value.firstIndex(of: "="), i != value.startIndex else { return }
            let content = String(value[value.index(after: i)...])
            overrides[String(value[..<i])] = content.isEmpty ? nil : content
        default: terminal.colors.apply(key, value)
        }
    }
}
