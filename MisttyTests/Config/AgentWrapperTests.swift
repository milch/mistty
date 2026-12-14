import Foundation
import XCTest
@testable import Mistty
@testable import MisttyShared

final class AgentWrapperTests: XCTestCase {
  func testWrapperForwarding() throws {
    let r = try runFake(["a b", "", "*", "--", "-q"])
    XCTAssertEqual(r.arguments, ["a b", "", "*", "--", "-q"])
    XCTAssertEqual(r.exit, 37)
    XCTAssertTrue(try MisttyConfig.parse("").integrations.claude)
    XCTAssertFalse(try MisttyConfig.parse("[integrations]\ncodex=false").integrations.codex)
  }

  func testMissingTarget() throws {
    let r = try runFake([], target: false)
    XCTAssertEqual(r.exit, 127)
    XCTAssertTrue(r.error.contains("could not find an executable for claude"))
  }

  func testExplicitOverride() throws {
    let r = try runFake(["a b", ""], override: true)
    XCTAssertEqual(r.arguments, ["override", "a b", ""])
    XCTAssertEqual(r.exit, 38)
  }

  func testVersionAndPrintBypassClaudeIntegration() throws {
    for args in [["--version"], ["-p", "quoted prompt"]] {
      let r = try runFake(args, prepare: true)
      XCTAssertEqual(r.arguments, args)
      XCTAssertEqual(r.exit, 37)
      XCTAssertEqual(r.registration, "")
    }
  }

  func testCodexExecPassesThrough() throws {
    let args = ["-c", "model=x", "exec", "quoted prompt", ""]
    let r = try runFake(args, agent: "codex", prepare: true)
    XCTAssertEqual(r.arguments, args)
    XCTAssertEqual(r.exit, 37)
    XCTAssertEqual(r.registration, "")
  }

  func testCodexPrependsHookArgumentsBeforeResume() throws {
    let args = ["--config=hooks.Stop=[]", "resume", "--last", "--no-daemon", "--", "quoted prompt", ""]
    let launch = try runFake(args, agent: "codex", prepare: true)
    let overrides = CodexHookArguments.make(argv: args)
    XCTAssertFalse(overrides.isEmpty)
    XCTAssertEqual(launch.arguments, overrides + args)
    XCTAssertEqual(launch.exit, 37)
    let request = launch.registration.split(separator: "\n")
    XCTAssertEqual(request.prefix(3), ["agent", "register", "codex"])
    XCTAssertEqual(request.last.flatMap { Int32($0) }, launch.pid)
  }

  func testCodexFallsBackOnPreparationOrRegistrationFailure() throws {
    let args = ["resume", "--last", "quoted prompt", ""]
    let preparation = try runFake(args, agent: "codex", prepare: true, preparationSucceeds: false)
    XCTAssertEqual(preparation.arguments, args)
    XCTAssertEqual(preparation.registration, "")
    XCTAssertEqual(preparation.exit, 37)

    let registration = try runFake(args, agent: "codex", prepare: true, registrationSucceeds: false)
    XCTAssertEqual(registration.arguments, args)
    XCTAssertEqual(registration.exit, 37)
    XCTAssertTrue(registration.registration.contains("register"))
  }

  func testNoSocketBypassesPreparedIntegration() throws {
    let r = try runFake(["--resume"], prepare: true, socket: false)
    XCTAssertEqual(r.arguments, ["--resume"])
    XCTAssertEqual(r.exit, 37)
    XCTAssertEqual(r.registration, "")
  }

  func testRecursiveShimUsesNextExecutable() throws {
    let r = try runFake(["--resume", ""], recursive: true, prepare: true, registrationSucceeds: false)
    XCTAssertEqual(r.arguments, ["--resume", ""])
    XCTAssertEqual(r.exit, 37)
    XCTAssertEqual(r.registration.split(separator: "\n").count, 4)
  }

  func testDisabledAutomaticPathAllowsExplicitInvocation() throws {
    let r = try runFake(["--resume", "", "--", "interactive prompt"], automatic: false, prepare: true)
    XCTAssertEqual(r.arguments.prefix(3), ["--resume", "", "--plugin-dir"])
    XCTAssertTrue(r.arguments.dropFirst(3).first?.hasSuffix("/Resources/plugins/claude") == true)
    XCTAssertEqual(r.arguments.suffix(2), ["--", "interactive prompt"])
    XCTAssertEqual(r.exit, 37)
    let request = r.registration.split(separator: "\n")
    XCTAssertEqual(request.prefix(3), ["agent", "register", "claude"])
    XCTAssertEqual(request.last.flatMap { Int32($0) }, r.pid)
  }

  func testConfigRoundTripAndIndependentShims() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = try MisttyConfig.parse("[integrations]\nclaude=false")
    XCTAssertFalse(config.integrations.claude)
    XCTAssertTrue(config.integrations.codex)
    let save = root.appendingPathComponent("config.toml")
    try config.save(to: save)
    XCTAssertEqual(try MisttyConfig.loadThrowing(from: save).integrations, config.integrations)
    XCTAssertEqual(config.integrations.shimDirectories(in: root), [root.path + "/shims/codex"])
  }

  private struct Launch {
    let arguments: [String]
    let exit: Int32
    let error: String
    let registration: String
    let pid: Int32
  }

  private func runFake(
    _ args: [String],
    agent: String = "claude",
    target: Bool = true,
    override: Bool = false,
    recursive: Bool = false,
    automatic: Bool = true,
    prepare: Bool = false,
    socket: Bool = true,
    registrationSucceeds: Bool = true,
    preparationSucceeds: Bool = true
  ) throws -> Launch {
    let files = FileManager.default
    let root = try makeTemporaryDirectory()
    defer { try? files.removeItem(at: root) }

    let contents = root.appendingPathComponent("Test App.app/Contents")
    let resources = contents.appendingPathComponent("Resources")
    let bin = resources.appendingPathComponent("bin")
    let shim = resources.appendingPathComponent("shims/\(agent)")
    let duplicate = root.appendingPathComponent("another shim")
    let recursiveShim = root.appendingPathComponent("recursive shim")
    let real = root.appendingPathComponent("real")
    let cliDir = contents.appendingPathComponent("MacOS")
    for dir in [bin, shim, duplicate, recursiveShim, real, cliDir] {
      try files.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Integrations/launch")
    try files.copyItem(at: source, to: resources.appendingPathComponent("launch"))
    let explicit = bin.appendingPathComponent(agent)
    try files.createSymbolicLink(atPath: explicit.path, withDestinationPath: "../launch")
    let first = shim.appendingPathComponent(agent)
    try files.createSymbolicLink(atPath: first.path, withDestinationPath: "../../bin/\(agent)")
    try files.createSymbolicLink(at: duplicate.appendingPathComponent(agent), withDestinationURL: first)

    if target {
      try writeExecutable(#"for arg; do printf '%s\0' "$arg"; done"# + "\nexit 37",
                          at: real.appendingPathComponent(agent))
    }
    let alternate = root.appendingPathComponent("alternate command")
    if override {
      try writeExecutable(#"printf '%s\0' override; for arg; do printf '%s\0' "$arg"; done"# + "\nexit 38",
                          at: alternate)
    }
    if recursive {
      try writeExecutable(#"exec "$MISTTY_BIN_DIR/claude" "$@""#,
                          at: recursiveShim.appendingPathComponent(agent))
    }

    let registrationLog = root.appendingPathComponent("registration")
    let codexArgs = root.appendingPathComponent("codex-args")
    if prepare {
      let plugin = resources.appendingPathComponent("plugins/claude")
      for path in [".claude-plugin/plugin.json", "hooks/hooks.json"] {
        let manifest = plugin.appendingPathComponent(path)
        try files.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: manifest, atomically: true, encoding: .utf8)
      }
      try Data(CodexHookArguments.make(argv: args).flatMap { $0.utf8 + [0] }).write(to: codexArgs)
      var helper = """
        if [[ "$1:$2:$3" == agent:codex-args:-- ]]; then
          /bin/cat "$CODEX_ARGS"
          exit \(preparationSucceeds ? 0 : 1)
        fi
        """ + "\n"
      helper += #"printf '%s\n' "$@" >> "$REGISTRATION_LOG""# + "\n"
      helper += registrationSucceeds ? "printf '%s\\n' 0C837AC4-5ECA-4E92-A676-F9430686D001" : "exit 1"
      try writeExecutable(helper, at: cliDir.appendingPathComponent("mistty-cli"))
    }

    let process = Process()
    process.executableURL = automatic ? first : explicit
    process.arguments = args
    process.currentDirectoryURL = root
    process.environment = [
      "HOME": root.path,
      "PATH": ([automatic ? [shim.path, duplicate.path, shim.path] : [],
                recursive ? [recursiveShim.path] : [], [real.path]]).flatMap { $0 }.joined(separator: ":"),
      "MISTTY_PANE_ID": "1",
      "MISTTY_PANE_INSTANCE": "BD417369-2548-4185-9206-EE883A3CD286",
      "REGISTRATION_LOG": registrationLog.path,
      "CODEX_ARGS": codexArgs.path,
    ]
    if socket { process.environment?["MISTTY_SOCKET"] = root.appendingPathComponent("mistty.sock").path }
    if override { process.environment?["MISTTY_REAL_CLAUDE"] = alternate.path }
    if recursive { process.environment?["MISTTY_BIN_DIR"] = bin.path }
    let output = Pipe()
    let error = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = error
    try process.run()
    process.waitUntilExit()

    let arguments = output.fileHandleForReading.readDataToEndOfFile()
      .split(separator: 0, omittingEmptySubsequences: false).dropLast()
      .map { String(decoding: $0, as: UTF8.self) }
    return Launch(
      arguments: arguments,
      exit: process.terminationStatus,
      error: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
      registration: (try? String(contentsOf: registrationLog, encoding: .utf8)) ?? "",
      pid: process.processIdentifier
    )
  }

  private func makeTemporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func writeExecutable(_ body: String, at file: URL) throws {
    try ("#!/bin/bash\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
  }
}
