import Darwin
import Foundation
import MisttyShared

package struct JobLauncher: Sendable {
    private let socket: String
    private let home: URL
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
        let original = command
        if hasResources {
            env["GHOSTTY_RESOURCES_DIR"] = ghostty.path
            env["TERMINFO"] = resources.appendingPathComponent("terminfo").path
            env["XDG_DATA_DIRS"] = "/usr/local/share:/usr/share:" + resources.path
            env["MANPATH"] = ":" + resources.appendingPathComponent("man").path
            integrate(config.shellIntegration, at: ghostty.appendingPathComponent("shell-integration"),
                      command: &command, environment: &env)
        }
        env.merge(config.overrides) { _, override in override }
        let mistty = config.integrations.environment(pane: request.pane, socket: socket,
                                                    resources: resources, executableDirectory: executable,
                                                    inherited: env)
        env.merge(mistty) { _, value in value }
        var argv = login
        if !login.isEmpty, FileManager.default.fileExists(atPath: home.appendingPathComponent(".hushlogin").path) {
            argv.insert("-q", at: 1)
        }
        if direct && original == command {
            argv += command.components(separatedBy: " ")
        } else {
            argv += ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(command)"]
        }
        let input = request.mode.initialInput(request.command) ?? ""
        return LaunchSettings(argv: argv, cwd: request.directory, environment: env,
                              initialBytes: Data(input.utf8), size: size,
                              waitAfterCommand: request.waitAfterCommand || config.waitAfterCommand)
    }

    private func integrate(_ setting: String, at directory: URL, command: inout String,
                           environment env: inout [String: String]) {
        guard let executable = command.split(whereSeparator: \.isWhitespace).first,
              FileManager.default.fileExists(atPath: directory.path) else { return }
        let detected = (String(executable) as NSString).lastPathComponent
        let name = setting == "detect" ? detected : setting
        let arguments = command.dropFirst(executable.count)
        switch name {
        case "zsh":
            env["ZDOTDIR"] = directory.appendingPathComponent("zsh").path
        case "fish", "elvish", "nu", "nushell":
            env["GHOSTTY_SHELL_INTEGRATION_XDG_DIR"] = directory.path
            env["XDG_DATA_DIRS"] = directory.path + ":" + (env["XDG_DATA_DIRS"] ?? "")
            if name == "nu" || name == "nushell", arguments.isEmpty {
                command += " --execute 'use ghostty *'"
            }
        case "bash":
            let script = directory.appendingPathComponent("bash/ghostty.bash").path
            guard executable != "/bin/bash" || setting == "bash", arguments.isEmpty,
                  FileManager.default.fileExists(atPath: script) else { return }
            env["ENV"] = script
            env["GHOSTTY_BASH_INJECT"] = "1"
            env["HISTFILE"] = home.appendingPathComponent(".bash_history").path
            env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] = "1"
            command += " --posix"
        default: break
        }
    }
}
