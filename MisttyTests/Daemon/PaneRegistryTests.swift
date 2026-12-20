import Foundation
import MisttyShared
import XCTest

final class PaneRegistryTests: XCTestCase {
    struct Report: Decodable {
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

    func testWorkspaceJobs() throws {
        let checks = try DaemonFixture.workspaceProbe()
        for check in ["epoch", "failure", "detached", "hidden", "closed", "reopened", "rollback",
                      "released", "reopenedShell", "command", "shellWrap", "wait", "waitResize", "dismiss", "ssh", "normalExit"] {
            XCTAssertEqual(checks[check], true, check)
        }
    }
}
