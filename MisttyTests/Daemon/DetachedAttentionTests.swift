import Darwin
import MisttyShared
import XCTest

final class DetachedAttentionTests: HeadlessCLIFixture {
    private struct Report: Decodable {
        struct Attention: Decodable {
            let status: AgentStatus?
            let unread: Bool
            let order: UInt64
        }
        let first: Attention
        let second: Attention
        let oldLaunchAccepted: Bool
        let bannersOnAttach: Int
        let liveBanner: Bool
        let reviewed: Bool
        let viewed: Bool
        let effects: Bool
    }

    func testAttentionCountsIncludeHiddenPanesAndStayScoped() throws {
        struct Row: Decodable { let attentionCount: Int? }
        let paths = try startPane()
        try cli(paths, ["pane", "create", "--tab", "1", "--direction", "horizontal"])
        try cli(paths, ["tab", "create", "--session", "1"])
        try cli(paths, ["session", "create"])
        try cli(paths, ["window", "create"])
        try cli(paths, ["pane", "status", "needs-input", "--pane", "1"])
        try cli(paths, ["pane", "status", "done", "--pane", "2"])
        func counts(_ args: [String]) throws -> [Int?] {
            try call(paths, args, as: [Row].self).map(\.attentionCount)
        }
        XCTAssertEqual(try counts(["tab", "list", "--session", "1"]), [2, 0])
        XCTAssertEqual(try counts(["session", "list"]), [2, 0])
        XCTAssertEqual(try counts(["window", "list"]), [2, 0])
        let text = String(decoding: try cli(paths, ["session", "list", "--format", "human"]), as: UTF8.self)
        XCTAssertTrue(text.contains("Attention"), text)
        try cli(paths, ["pane", "status", "working", "--pane", "2"])
        for scope in ["tab", "session", "window"] {
            XCTAssertEqual(try call(paths, [scope, "get", "1"], as: Row.self).attentionCount, 1)
        }
    }

    func testTwoAgentsAndLateReview() throws {
        let report = try DaemonFixture.run(Data(#"{"chunks":[],"attention":true}"#.utf8), as: Report.self)
        let first = report.first, second = report.second
        let oldLaunchAccepted = report.oldLaunchAccepted, bannersOnAttach = report.bannersOnAttach
        XCTAssertEqual(first.status, .done)
        XCTAssertTrue(first.unread)
        XCTAssertTrue(second.unread)
        XCTAssertFalse(oldLaunchAccepted)
        XCTAssertEqual(bannersOnAttach, 0)
        XCTAssertLessThan(first.order, second.order)
        XCTAssertTrue(report.liveBanner)
        XCTAssertTrue(report.reviewed)
        XCTAssertTrue(report.viewed)
        XCTAssertTrue(report.effects)
    }

    func testClaudeBindingAndNotificationPolicy() throws {
        let paths = try start()
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[notifications]\nenabled = false".write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"])
        try cli(paths, ["window", "create"])
        let command = #"sh -c 'printf "\033]9;hidden\007"; echo ready-$$; cat'"#
        try cli(paths, ["session", "create", "--exec", command])
        let output = try grid(paths, containing: "ready-")
        let pid = try XCTUnwrap(output.components(separatedBy: "ready-").last.flatMap { Int($0.prefix { $0.isNumber }) })
        func pane() throws -> PaneResponse {
            try call(paths, ["pane", "active"], as: PaneResponse.self)
        }
        let first = try pane()
        XCTAssertNil(first.notificationBody)
        var common: [String: Any] = ["v": 1, "paneId": first.id, "instance": try XCTUnwrap(first.instance).uuidString]
        @discardableResult
        func send(_ method: String, _ fields: [String: Any], reject: Bool = false) throws -> Data {
            var payload = common.merging(fields) { _, new in new }
            payload["method"] = method
            let reply = try request(paths, payload)
            if reject { XCTAssertEqual(try failure(reply).error, .invalidArgument) }
            else { XCTAssertEqual(reply.first, 0) }
            return reply.dropFirst()
        }
        let registration = try send("registerAgent", ["agent": "claude", "pid": pid])
        common["generation"] = try JSONDecoder().decode([String: String].self, from: registration)["generation"]
        let id = UUID().uuidString
        common["sessionID"] = id
        try send("reportAgent", ["status": "idle", "hook": "SessionStart"])
        try send("reportAgent", ["status": "needs-input"])
        XCTAssertEqual(try pane().status, .idle)
        try send("reportAgent", ["status": "done"])
        try send("reportAgent", ["status": "idle", "hook": "SessionStart"])
        XCTAssertEqual(try pane().status, .done)
        try send("endAgent", ["hook": "SessionEnd"])
        XCTAssertNil(try pane().status)
        try send("reportAgent", ["status": "working"], reject: true)
        common["sessionID"] = UUID().uuidString
        try send("reportAgent", ["status": "idle", "hook": "SessionStart"])
        try send("endAgent", ["sessionID": id], reject: true)
        XCTAssertEqual(try pane().status, .idle)
        try cli(paths, ["window", "close", "1"])
    }

    func testDetachedHooksAndProcessExit() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        let cliPath = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("MisttyCLI").path
        let script = URL(filePath: paths.directory).appendingPathComponent("agent")
        try #"""
        export MISTTY_TEST_NO_LAUNCH=1 MISTTY_WRAPPER_PID=$$
        export MISTTY_AGENT_GENERATION=$("$1" agent register codex $$)
        echo "$$ $MISTTY_AGENT_GENERATION" > "$HOME/registered-$MISTTY_PANE_ID"
        printf '{"hook_event_name":"Stop","session_id":"%s"}' "$2" | "$1" agent hook codex
        while read action; do
          case "$action" in
            notify) printf '\033]777;notify;build;complete\007' ;;
            exit) exit ;;
          esac
        done
        """#.write(to: script, atomically: true, encoding: .utf8)
        let ids = [UUID().uuidString, UUID().uuidString]
        for id in ids {
            try cli(paths, ["session", "create", "--directory", paths.directory])
            try cli(paths, ["pane", "run-command", "sh ./agent '\(cliPath)' \(id)"])
        }
        func pane(_ id: Int) throws -> PaneResponse {
            try call(paths, ["pane", "get", "\(id)"], as: PaneResponse.self)
        }
        func wait(_ check: () throws -> Bool) throws {
            let end = DispatchTime.now() + 3
            while try !check() {
                guard DispatchTime.now() < end else { throw DaemonFixture.Failure.timeout }
                usleep(10_000)
            }
        }
        try wait { try pane(1).status == .done && pane(2).status == .done }
        XCTAssertEqual(try pane(1).unread, true)
        XCTAssertEqual(try pane(2).unread, true)
        let state = try call(paths, ["debug", "state"], as: WorkspaceSnapshot.self)
        XCTAssertEqual(state.windows.first?.sessions.compactMap { session -> String? in
            guard case let .leaf(pane) = session.tabs.first?.layout else { return nil }
            return pane.agentSession?.sessionID
        }, ids)
        let instance = try XCTUnwrap(pane(1).instance).uuidString
        let registration = try String(contentsOfFile: paths.directory + "/registered-1", encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        let pid = try XCTUnwrap(registration.first.flatMap(Int.init))
        let generation = try XCTUnwrap(registration.last)
        func reject(_ method: String, _ fields: [String: Any]) throws {
            let base: [String: Any] = ["v": 1, "method": method, "paneId": 1, "instance": instance]
            let reply = try request(paths, base.merging(fields) { _, new in new })
            XCTAssertEqual(try failure(reply).error, .invalidArgument)
        }
        try reject("registerAgent", ["pid": getpid(), "agent": "codex"])
        try reject("registerAgent", ["pid": pid, "agent": "codex", "instance": UUID().uuidString])
        try reject("reportAgent", ["generation": generation, "sessionID": ids[1], "status": "working"])
        try reject("endAgent", ["generation": UUID().uuidString, "sessionID": ids[0]])
        try cli(paths, ["pane", "status", "idle", "--pane", "1"], status: 3)
        try cli(paths, ["pane", "run-command", "notify", "--pane", "1"])
        try wait { try pane(1).notificationBody == "complete" }
        try cli(paths, ["pane", "run-command", "exit", "--pane", "1"])
        try wait { try pane(1).status == nil }
        XCTAssertEqual(try pane(1).notificationTitle, "build")
        XCTAssertEqual(try pane(1).unread, true)
        try reject("registerAgent", ["pid": pid, "agent": "codex"])
        try reject("reportAgent", ["generation": generation, "sessionID": ids[0], "status": "working"])
        try cli(paths, ["pane", "status", "working", "--pane", "1"])
        XCTAssertEqual(try pane(1).agent, "manual")
        XCTAssertEqual(try pane(2).status, .done)
        try cli(paths, ["window", "close", "1"])
    }
}
