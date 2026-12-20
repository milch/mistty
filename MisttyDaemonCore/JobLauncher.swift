import Darwin
import Foundation
import MisttyShared

package struct JobLauncher: Sendable {
    private let socket: String
    let home: URL
    private let shell: String
    private let login: [String]
    private let baseline: [String: String]

    package init(paths: DaemonPaths) throws {
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(16384, sysconf(_SC_GETPW_R_SIZE_MAX)))
        let (name, home, shell) = try buffer.withUnsafeMutableBufferPointer { bytes in
            let error = getpwuid_r(getuid(), &record, bytes.baseAddress!, bytes.count, &result)
            guard error == 0, result != nil else { throw POSIXError(.init(rawValue: error) ?? .ENOENT) }
            return (String(cString: record.pw_name), URL(filePath: String(cString: record.pw_dir)),
                    String(cString: record.pw_shell))
        }
        var temp = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &temp, temp.count)
        guard length > 1, length <= temp.count else { throw POSIXError(.ENOENT) }
        self.init(paths: paths, home: home, name: name, shell: shell,
                  temp: String(decoding: temp.prefix(length - 1).map(UInt8.init(bitPattern:)), as: UTF8.self),
                  session: ProcessInfo.processInfo.environment, useLogin: true)
    }

    package init(paths: DaemonPaths, home: URL, name: String, shell: String,
                 temp: String, session: [String: String], useLogin: Bool) {
        socket = paths.cli
        self.home = home
        self.shell = shell
        login = useLogin ? ["/usr/bin/login", "-flp", name] : []
        var env = ["USER": name, "LOGNAME": name, "HOME": home.path, "SHELL": shell,
                   "TMPDIR": temp, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        for key in ["LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
                    "LC_NUMERIC", "LC_TIME"] {
            if let value = session[key], !value.isEmpty { env[key] = value }
        }
        var info = stat()
        if let agent = session["SSH_AUTH_SOCK"], agent.hasPrefix("/"),
           stat(agent, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() {
            env["SSH_AUTH_SOCK"] = agent
        }
        #if DEBUG || MISTTY_PROFILE
        if let root = DaemonMode.fixtureRoot, root == home.path {
            env["XDG_STATE_HOME"] = root
        }
        #endif
        baseline = env
    }

    package func prepare(_ request: LaunchRequest) throws -> LaunchSettings {
        let size = request.lastSize ?? GridSize(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0)
        guard request.directory.isFileURL, request.bundleURL.isFileURL,
              size.rows > 0, size.columns > 0, Int(size.rows) * Int(size.columns) <= 1_048_576,
              size.pixelWidth <= UInt16.max, size.pixelHeight <= UInt16.max
        else { throw POSIXError(.EINVAL) }
        let config = LaunchConfig(home: home)
        let contents = request.bundleURL.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        let executable = contents.appendingPathComponent("MacOS").path
        let ghostty = resources.appendingPathComponent("ghostty")
        let hasResources = FileManager.default.fileExists(
            atPath: resources.appendingPathComponent("terminfo/78/xterm-ghostty").path)
        var env = baseline
        env["PATH", default: ""] += ":" + executable
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "ghostty"
        env["TERM_PROGRAM_VERSION"] = "1.4.0"
        env["GHOSTTY_BIN_DIR"] = executable
        env["GHOSTTY_SHELL_FEATURES"] = config.shellFeatures
        env["TERM"] = hasResources ? config.term : "xterm-256color"
        let explicit = request.mode == .command ? request.command : nil
        var command = explicit.flatMap { $0.isEmpty ? nil : $0 } ?? config.command ?? shell
        let useConfig = (explicit ?? "").isEmpty && config.command != nil
        let direct = useConfig && command.hasPrefix("direct:")
        if direct || (useConfig && command.hasPrefix("shell:")) {
            command = String(command.dropFirst(direct ? 7 : 6)).trimmingCharacters(in: .whitespaces)
        }
        guard !command.isEmpty else { throw POSIXError(.EINVAL) }
        var integrated: [String]?
        if hasResources {
            env["GHOSTTY_RESOURCES_DIR"] = ghostty.path
            env["TERMINFO"] = resources.appendingPathComponent("terminfo").path
            env["XDG_DATA_DIRS"] = "/usr/local/share:/usr/share:" + resources.path
            env["MANPATH"] = ":" + resources.appendingPathComponent("man").path
            integrated = integrate(config.shellIntegration, at: ghostty.appendingPathComponent("shell-integration"),
                                   command: command, direct: direct, environment: &env)
        }
        env.merge(config.overrides) { _, override in override }
        env["PWD"] = request.directory.path
        let mistty = config.integrations.environment(pane: request.pane, socket: socket,
                                                    resources: resources, executableDirectory: executable,
                                                    inherited: env)
        env.merge(mistty) { _, value in value }
        var argv = login
        if !login.isEmpty, FileManager.default.fileExists(atPath: home.appendingPathComponent(".hushlogin").path) {
            argv.insert("-q", at: 1)
        }
        if direct {
            argv += integrated ?? command.components(separatedBy: " ")
        } else {
            if let integrated { command = integrated.joined(separator: " ") }
            argv += ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(command)"]
        }
        let input = request.mode.initialInput(request.command) ?? ""
        return LaunchSettings(argv: argv, cwd: request.directory, environment: env,
                              initialBytes: Data(input.utf8), size: size,
                              waitAfterCommand: request.waitAfterCommand || config.waitAfterCommand)
    }

    private func integrate(_ setting: String, at directory: URL, command: String, direct: Bool,
                           environment env: inout [String: String]) -> [String]? {
        guard setting != "none", FileManager.default.fileExists(atPath: directory.path),
              let arguments = ShellArgument.parse(command, direct: direct),
              let executable = arguments.first else { return nil }
        let detected = (executable.value as NSString).lastPathComponent
        let name = setting == "detect" ? detected : setting
        switch name {
        case "zsh":
            let zsh = directory.appendingPathComponent("zsh")
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: zsh.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            env["ZDOTDIR"] = zsh.path
            return nil
        case "fish", "elvish", "nu", "nushell":
            env["GHOSTTY_SHELL_INTEGRATION_XDG_DIR"] = directory.path
            env["XDG_DATA_DIRS"] = directory.path + ":" + (env["XDG_DATA_DIRS"] ?? "")
            guard name == "nu" || name == "nushell" else { return nil }
            for argument in arguments.dropFirst() {
                if argument.endsOptions { break }
                if argument.hasCommandFlag || ["--command", "--lsp"].contains(argument.value) { return nil }
            }
            let startup = direct ? "use ghostty *" : "'use ghostty *'"
            return [executable.raw, "--execute", startup] + arguments.dropFirst().map(\.raw)
        case "bash":
            let script = directory.appendingPathComponent("bash/ghostty.bash").path
            guard executable.value != "/bin/bash" || setting == "bash",
                  FileManager.default.fileExists(atPath: script) else { return nil }
            var result = [executable.raw, "--posix"]
            var inject = ["1"]
            var rcfile: String?
            var rest = arguments.dropFirst()
            while let argument = rest.popFirst() {
                if argument.endsOptions {
                    result.append(argument.raw)
                    result += rest.map(\.raw)
                    break
                }
                if argument.hasCommandFlag || argument.value == "--posix" { return nil }
                switch argument.value {
                case "--norc", "--noprofile": inject.append(argument.value)
                case "--rcfile", "--init-file": rcfile = rest.popFirst()?.value
                default: result.append(argument.raw)
                }
            }
            env["ENV"] = script
            env["GHOSTTY_BASH_INJECT"] = inject.joined(separator: " ")
            env["GHOSTTY_BASH_RCFILE"] = rcfile
            env["HISTFILE"] = home.appendingPathComponent(".bash_history").path
            env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] = "1"
            return result
        default: return nil
        }
    }
}

private struct ShellArgument {
    let raw: String
    let value: String

    var endsOptions: Bool { value == "-" || value == "--" }
    var hasCommandFlag: Bool { value.hasPrefix("-") && !value.hasPrefix("--") && value.contains("c") }

    static func parse(_ command: String, direct: Bool) -> [Self]? {
        if direct { return command.components(separatedBy: " ").map { Self(raw: $0, value: $0) } }
        var arguments: [Self] = []
        var remaining = command[...]
        while let start = remaining.firstIndex(where: { !$0.isWhitespace }) {
            remaining = remaining[start...]
            var quote: Character?
            var value = ""
            while let character = remaining.first {
                if quote == nil, character.isWhitespace { break }
                remaining.removeFirst()
                if character == quote {
                    quote = nil
                } else if quote == nil, character == "'" || character == "\"" {
                    quote = character
                } else if character == "\\", quote != "'" {
                    guard let escaped = remaining.popFirst() else { return nil }
                    if quote == "\"", !"\"\\$\u{60}\n".contains(escaped) { value.append("\\") }
                    if escaped != "\n" { value.append(escaped) }
                } else {
                    value.append(character)
                }
            }
            guard quote == nil else { return nil }
            arguments.append(Self(raw: String(command[start..<remaining.startIndex]), value: value))
        }
        return arguments
    }
}
