import Foundation

public enum CodexHookArguments {
  private static let events = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse",
    "Interrupt", "Stop", "SessionEnd",
  ]
  private static let permissionRecoveryEvents: Set<String> = ["PostToolUse", "Interrupt", "Stop"]
  private static let handler = #"[{hooks=[{type="command",command='"$MISTTY_AGENT_CLI" agent hook codex >/dev/null 2>&1 || :',timeout=3}]}]"#
  private static let valueOptions: Set<String> = [
    "-a", "--ask-for-approval", "-C", "--cd", "-i", "--image", "-m", "--model",
    "-p", "--profile", "-s", "--sandbox", "--add-dir", "--enable", "--disable",
    "--local-provider", "--env", "--remote-auth-token-env",
  ]
  private static let passthroughCommands: Set<String> = [
    "agents", "exec", "e", "review", "login", "logout", "mcp", "mcp-server", "plugin",
    "app-server", "remote-control", "app", "completion", "update", "doctor", "sandbox",
    "debug", "apply", "a", "cloud", "queue", "archive", "delete", "migrate-rollouts",
    "migrate-nfs-db", "unarchive", "exec-server", "features", "help",
  ]

  public static func make(argv: [String]) -> [String] {
    var arguments = argv.makeIterator()
    var foundCommand = false
    var excluded: Set<String> = []

    while let argument = arguments.next(), argument != "--" {
      let option = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      switch option[0] {
      case "--help", "-h", "--version", "-V", "--remote", "--cloud",
           "--dangerously-bypass-hook-trust":
        return []
      default:
        break
      }

      let assignment: String
      if argument == "-c" || argument == "--config" {
        guard let value = arguments.next() else { return [] }
        assignment = value
      } else if argument.hasPrefix("--config=") || argument.hasPrefix("-c=") {
        assignment = String(option[1])
      } else if argument.hasPrefix("-c"), argument.count > 2 {
        assignment = String(argument.dropFirst(2))
      } else {
        if valueOptions.contains(argument) {
          _ = arguments.next()
        } else if !argument.hasPrefix("-"), !foundCommand {
          if passthroughCommands.contains(argument) { return [] }
          foundCommand = true
        }
        continue
      }

      guard let equals = assignment.firstIndex(of: "=") else { return [] }
      let path = assignment[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: ".", omittingEmptySubsequences: false)
      guard path.first == "hooks" else { continue }
      guard path.count > 1 else { return [] }
      excluded.insert(String(path[1]))
    }

    if !excluded.isDisjoint(with: permissionRecoveryEvents) {
      excluded.insert("PermissionRequest")
    }
    return events.filter { !excluded.contains($0) }.flatMap { ["-c", "hooks.\($0)=\(handler)"] }
  }
}
