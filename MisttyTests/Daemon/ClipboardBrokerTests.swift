import XCTest
import MisttyShared
@testable import Mistty

final class ClipboardBrokerTests: XCTestCase {
    private struct Report: Decodable {
        enum Decision: String, Decodable { case deny, allow }
        struct Pane: Decodable { let completedQueries: Int }
        let decisions: [Decision]
        let otherPane: Pane
        let lateReplyAccepted: Bool
        let temporaryGrantSurvived: Bool
        let queuedInput: Bool
        let full: Bool
        let timedOut: Bool
        let detached: Bool
        let changedJob: Bool
        let osc52: Bool
        let kitty: Bool
        let paste: Bool
        let rechecked: Bool
        let focus: Bool
        let blocked: Bool
        let foreground: Bool
    }

    func testDisconnectWhilePrompted() throws {
        let report = try DaemonFixture.run(Data(#"{"chunks":[],"clipboard":true}"#.utf8), as: Report.self)
        let decisions = report.decisions, otherPane = report.otherPane
        let lateReplyAccepted = report.lateReplyAccepted, temporaryGrantSurvived = report.temporaryGrantSurvived
        XCTAssertEqual(decisions, [.deny])
        XCTAssertEqual(otherPane.completedQueries, 1)
        XCTAssertFalse(lateReplyAccepted)
        XCTAssertFalse(temporaryGrantSurvived)
        XCTAssertTrue(report.queuedInput)
        XCTAssertTrue(report.full)
        XCTAssertTrue(report.timedOut)
        XCTAssertTrue(report.detached)
        XCTAssertTrue(report.changedJob)
        XCTAssertTrue(report.osc52)
        XCTAssertTrue(report.kitty)
        XCTAssertTrue(report.paste)
        XCTAssertTrue(report.rechecked)
        XCTAssertTrue(report.focus)
        XCTAssertTrue(report.blocked)
        XCTAssertTrue(report.foreground)
    }
}

extension ClipboardBrokerTests {
    @MainActor
    func testGhosttyDenialOverridesAllowRuleAndCancelsPendingWrites() throws {
        let process = try JSONDecoder().decode(ClipboardProcess.self, from: Data(
            #"{"pid":21,"group":21,"seconds":42,"microseconds":1,"executable":"fixture"}"#.utf8))
        let attachment = UUID(), pane = PaneIdentity(id: 7)
        var config = MisttyConfig()
        var replies: [ClipboardDecision] = []
        let channel = DaemonClient.Clipboard(attachment: attachment, config: { config },
            read: { XCTFail("Unexpected read"); return nil }, write: { _ in XCTFail("Unexpected write") },
            prompt: { _, _ in XCTFail("Unexpected prompt"); return nil },
            reply: { replies.append($0.decision) })
        func request(_ operation: ClipboardRequest.Operation) -> ClipboardRequest.Key {
            let request = ClipboardRequest(attachment: attachment, pane: pane, session: 1,
                                           process: process, operation: operation)
            channel.receive(.request(request))
            return request.key
        }
        let pending = request(.write(Data("pending".utf8)))
        config = try MisttyConfig.parse("""
            allow_clipboard_read = "allow"
            [ghostty]
            clipboard-read = "deny"
            clipboard-write = "deny"
            """)
        channel.receive(.finished(pending, accepted: true))
        _ = request(.read(text: true, list: false))
        _ = request(.read(text: false, list: true))
        _ = request(.write(Data("copied".utf8)))
        XCTAssertEqual(replies, [.allow(text: nil, available: false, persistence: .once), .deny, .deny, .deny])
    }

    @MainActor
    func testWritePromptRechecksResolvedGhosttyPolicy() throws {
        let process = try JSONDecoder().decode(ClipboardProcess.self, from: Data(
            #"{"pid":21,"group":21,"seconds":42,"microseconds":1,"executable":"fixture"}"#.utf8))
        let attachment = UUID(), pane = PaneIdentity(id: 7)
        var replies: [ClipboardDecision] = []
        var changes: [String] = []
        var access = "allow"
        var completion: ((DaemonClient.Clipboard.Choice) -> Void)?
        let channel = DaemonClient.Clipboard(attachment: attachment, config: { MisttyConfig() },
            ghosttyAccess: { $0 == .write ? access : "deny" },
            read: { XCTFail("Unexpected read"); return nil }, write: { changes.append($0) },
            prompt: { _, done in completion = done; return nil },
            reply: { replies.append($0.decision) })
        let pending = ClipboardRequest(attachment: attachment, pane: pane, session: 1,
                                       process: process, operation: .write(Data("pending".utf8)))
        channel.receive(.request(pending))
        access = "ask"
        channel.receive(.finished(pending.key, accepted: true))
        XCTAssertTrue(changes.isEmpty)
        replies.removeAll()
        for value in ["allowed", "canceled"] {
            let request = ClipboardRequest(attachment: attachment, pane: pane, session: 1,
                                           process: process, operation: .write(Data(value.utf8)))
            completion = nil
            channel.receive(.request(request))
            XCTAssertFalse(changes.contains(value))
            if value == "canceled" { access = "deny" }
            try XCTUnwrap(completion)(.allowOnce)
            channel.receive(.finished(request.key, accepted: true))
        }
        XCTAssertEqual(changes, ["allowed"])
        XCTAssertEqual(replies, [.allow(text: nil, available: false, persistence: .once), .deny])
    }

    @MainActor
    func testSessionPermissionRequiresAcknowledgementAndExpires() throws {
        let attachment = UUID(), pane = PaneIdentity(id: 7)
        let process = try JSONDecoder().decode(ClipboardProcess.self, from: Data(
            #"{"pid":21,"group":21,"seconds":42,"microseconds":1,"executable":"fixture"}"#.utf8))
        var replies: [ClipboardReply] = []
        var changes: [String] = []
        var config = MisttyConfig()
        var completions: [(DaemonClient.Clipboard.Choice) -> Void] = []
        var reads = 0
        let channel = DaemonClient.Clipboard(
            attachment: attachment, config: { config }, read: { reads += 1; return "fixture" },
            write: { changes.append($0) },
            prompt: { _, complete in completions.append(complete); return nil },
            reply: { replies.append($0) })
        func send(_ operation: ClipboardRequest.Operation = .read(text: true, list: true),
                  session: Int = 1) throws -> ClipboardRequest.Key {
            let request = ClipboardRequest(attachment: attachment, pane: pane, session: session,
                                           process: process, operation: operation)
            let data = try JSONEncoder().encode(ClipboardEvent.request(request))
            channel.receive(try JSONDecoder().decode(ClipboardEvent.self, from: data))
            return request.key
        }
        let expired = try send()
        XCTAssertEqual(reads, 0)
        try XCTUnwrap(completions.last)(.allowSession)
        channel.receive(.finished(expired, accepted: false))
        let accepted = try send()
        XCTAssertEqual(completions.count, 2)
        try XCTUnwrap(completions.last)(.allowSession)
        XCTAssertEqual(replies.last?.key, accepted)
        XCTAssertEqual(replies.last?.decision, .allow(text: Data("fixture".utf8), available: true, persistence: .session))
        channel.receive(.finished(accepted, accepted: true))
        let granted = try send()
        XCTAssertEqual(replies.last?.key, granted)
        XCTAssertEqual(completions.count, 2)
        channel.receive(.finished(granted, accepted: true))
        let unrelated = try send(session: 2)
        XCTAssertEqual(completions.count, 3)
        config.clipboardRead = .deny
        try XCTUnwrap(completions.last)(.allowOnce)
        XCTAssertEqual(replies.last?.decision, .deny)
        XCTAssertEqual(reads, 3)
        channel.receive(.finished(unrelated, accepted: true))
        config.clipboardRead = .prompt
        channel.receive(.closed(attachment: attachment, session: 1))
        _ = try send()
        XCTAssertEqual(completions.count, 4)
        let write = try send(.write(Data("copied".utf8)))
        XCTAssertTrue(changes.isEmpty)
        channel.receive(.finished(write, accepted: true))
        channel.receive(.finished(write, accepted: true))
        XCTAssertEqual(changes, ["copied"])
        let count = replies.count
        channel.disconnect()
        try XCTUnwrap(completions.last)(.allowSession)
        _ = try send()
        XCTAssertEqual(replies.count, count)
        XCTAssertEqual(reads, 3)
    }

    @MainActor
    func testConfiguredRulesSurviveDetachWithoutTemporaryOverride() throws {
        let process = try JSONDecoder().decode(ClipboardProcess.self, from: Data(
            #"{"pid":21,"group":21,"seconds":42,"microseconds":1,"executable":"fixture"}"#.utf8))
        var config = MisttyConfig()
        config.clipboardProcessRules = [.init(name: process.executable, mode: .deny)]
        let pane = PaneIdentity(id: 1)
        var replies: [ClipboardDecision] = []
        for _ in 0..<2 {
            let id = UUID()
            let client = DaemonClient.Clipboard(attachment: id, config: { config },
                read: { XCTFail("Denied read"); return nil }, write: { _ in XCTFail("Unexpected write") },
                prompt: { _, _ in XCTFail("Unexpected prompt"); return nil },
                reply: { replies.append($0.decision) })
            client.receive(.request(ClipboardRequest(attachment: UUID(), pane: pane, session: 1,
                process: process, operation: .read(text: true, list: false))))
            client.receive(.request(ClipboardRequest(attachment: id, pane: pane, session: 1,
                process: process, operation: .read(text: true, list: false))))
            client.disconnect()
        }
        XCTAssertEqual(replies, [.deny, .deny])
    }
}
