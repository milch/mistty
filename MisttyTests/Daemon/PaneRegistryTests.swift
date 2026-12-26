import Foundation
import MisttyShared
import XCTest

final class PaneRegistryTests: XCTestCase {
    struct ShellLaunch: Decodable {
        let argv: [String]
        let inject: String?
        let rcfile: String?
        let env: String?
        let xdg: String?
    }

    struct Report: Decodable {
        let shells: [String: ShellLaunch]
        let initialInputCount: Int
        let initialCells: [Int]
        let env: [String: String]
        let pane: PaneIdentity
        let exitsAfterDoubleClose: Int
        let root: String
        let command: [String]
        let loginEnvironment: [String: String]
        let freshEnvironment: [String: String]
        let sshExec: Bool
        let cwd: Bool
        let usedLastSize: Bool
        let directArgs: [String]
    }

    func testLifecycleAndLaunchIsolation() throws {
        let report = try DaemonFixture.registryProbe()
        let initialInputCount = report.initialInputCount
        let initialCells = report.initialCells
        let env = report.env
        let pane = report.pane
        let exitsAfterDoubleClose = report.exitsAfterDoubleClose
        XCTAssertEqual(initialInputCount, 1)
        XCTAssertEqual(initialCells, [80, 24])
        XCTAssertNil(env["PROJECT_SENTINEL"])
        XCTAssertEqual(env["MISTTY_PANE_INSTANCE"], pane.instance.uuidString)
        XCTAssertEqual(exitsAfterDoubleClose, 1)
        XCTAssertEqual(env["HOME"], report.root)
        XCTAssertEqual(env["TMPDIR"], report.root)
        XCTAssertEqual(env["LANG"], "fr_FR.UTF-8")
        XCTAssertNil(env["SSH_AUTH_SOCK"])
        XCTAssertEqual(env["MISTTY_SOCKET"], report.root + "/mistty-dev.sock")
        XCTAssertEqual(env["MISTTY_PANE_ID"], String(pane.id))
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertFalse(try XCTUnwrap(env["PATH"]).contains("/project"))
        XCTAssertTrue(report.sshExec)
        XCTAssertTrue(report.cwd)
        XCTAssertTrue(report.usedLastSize)
        XCTAssertEqual(report.command, ["/usr/bin/login", "-q", "-flp", "fixture",
                                        "/bin/bash", "--noprofile", "--norc", "-c", "exec -l /bin/zsh"])
        let login = report.loginEnvironment
        XCTAssertEqual(login["PWD"], report.root + "/alias")
        let resources = report.root + "/Fixture.app/Contents/Resources"
        XCTAssertEqual(login["SSH_AUTH_SOCK"], report.root + "/mistty.sock")
        XCTAssertEqual(report.directArgs, ["/usr/bin/login", "-q", "-flp", "fixture", "/bin/echo", "$HOME"])
        XCTAssertEqual(login["TERMINFO"], resources + "/terminfo")
        XCTAssertEqual(login["TERM"], "xterm-ghostty")
        XCTAssertEqual(login["ZDOTDIR"], resources + "/ghostty/shell-integration/zsh")
        XCTAssertEqual(login["GHOSTTY_SHELL_FEATURES"], "cursor:blink,path,sudo")
        XCTAssertEqual(login["MISTTY_SHIM_PATH"], resources + "/shims/codex")
        XCTAssertEqual(login["MISTTY_BIN_DIR"], resources + "/bin")
        XCTAssertEqual(login["MISTTY_PANE_ID"], String(pane.id))
        XCTAssertEqual(login["OVERRIDE"], "toml")
        XCTAssertTrue(try XCTUnwrap(login["PATH"]).hasPrefix(resources + "/shims/codex:"))
        XCTAssertNil(report.freshEnvironment["MISTTY_SHIM_PATH"])
        XCTAssertEqual(report.freshEnvironment["OVERRIDE"], "conf")
    }

    func testFlaggedShellIntegration() throws {
        let report = try DaemonFixture.registryProbe()
        let shells = report.shells
        let scripts = report.root + "/Fixture.app/Contents/Resources/ghostty/shell-integration"
        XCTAssertEqual(shells["login"]?.argv.last, "exec -l /opt/homebrew/bin/bash --posix -l")
        XCTAssertEqual(shells["login"]?.inject, "1")
        XCTAssertEqual(shells["login"]?.env, scripts + "/bash/ghostty.bash")
        XCTAssertEqual(shells["bash"]?.argv.last, #"exec -l "/Applications/My Tools/bash" --posix -l -- -c 'a b'"#)
        XCTAssertEqual(shells["bash"]?.inject, "1 --noprofile --norc")
        XCTAssertEqual(shells["bash"]?.rcfile, "/a b/rc")
        XCTAssertEqual(shells["quoted"]?.rcfile, "/a b/rc")
        XCTAssertEqual(shells["quoted"]?.argv.last, #"exec -l "/Applications/My Tools/bash" --posix"#)
        XCTAssertEqual(report.freshEnvironment["PAYLOAD"], #"{"ok":true}"#)
        XCTAssertNil(report.freshEnvironment["\"PAYLOAD"])
        XCTAssertEqual(shells["outer"]?.rcfile, "/my rc")
        XCTAssertEqual(shells["outer"]?.argv.last, "exec -l bash --posix -l")
        XCTAssertEqual(shells["outerNu"]?.argv.last, #"exec -l nu --execute 'use ghostty *' --login --config "/my rc""#)
        XCTAssertEqual(shells["init"]?.rcfile, "/my rc")
        XCTAssertEqual(shells["init"]?.argv.last, "exec -l bash --posix -i")
        XCTAssertEqual(shells["nu"]?.argv.last,
                       #"exec -l nu --execute 'use ghostty *' --login --config "/a b/config.nu" - --command"#)
        XCTAssertEqual(shells["direct"]?.argv, ["bash", "--posix", "-l", "--", "$HOME"])
        XCTAssertEqual(shells["directNu"]?.argv, ["nu", "--execute", "use ghostty *", "--login"])
        for key in ["posix", "command", "apple"] {
            XCTAssertNil(try XCTUnwrap(shells[key]).inject)
            XCTAssertNil(shells[key]?.env)
        }
        XCTAssertEqual(shells["command"]?.argv.last, "exec -l bash --norc -ic 'echo hi'")
        for key in ["nuCommand", "nuLsp", "nuShort"] {
            XCTAssertEqual(shells[key]?.xdg, scripts)
            XCTAssertFalse(try XCTUnwrap(shells[key]?.argv.last).contains("--execute"))
        }
    }

    func testAppearanceChangeUpdatesDetachedTerminalQueries() throws {
        let checks = try DaemonFixture.run(Data(#"{"chunks":[],"appearance":true}"#.utf8), as: [String: Bool].self)
        XCTAssertEqual(checks["day"], true)
        XCTAssertEqual(checks["night"], true)
    }

    func testWorkspaceJobs() throws {
        let checks = try DaemonFixture.workspaceProbe()
        for check in ["noExec", "noRestore", "heldInput", "once", "nonblockingClose", "parallelHangup", "epoch", "failure",
                      "detached", "fishPopupCwd", "splitCwd", "popupCwd", "hidden", "closed", "reopened", "rollback",
                      "released", "reopenedShell", "command", "shellWrap", "wait", "waitResize", "dismiss", "ssh", "normalExit"] {
            XCTAssertEqual(checks[check], true, check)
        }
    }
}
