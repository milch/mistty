import XCTest
@testable import Mistty
import MisttyShared

final class PaneAttentionTests: XCTestCase {
  func testReviewAndIndependentReasons() {
    var a = PaneAttention()
    a.apply(.agent("codex", .needsInput), viewed: true, sequence: 1)
    XCTAssertTrue(a.needsAttention)
    XCTAssertFalse(a.unread)
    a.apply(.osc("build", "failed"), viewed: false, sequence: 2)
    a.apply(.agent("codex", .working), viewed: false, sequence: 3)
    XCTAssertEqual(a.order, 1)
    a.apply(.review, viewed: true, sequence: 4)
    XCTAssertNil(a.order)
    a.apply(.agent("codex", .done), viewed: false, sequence: 5)
    a.apply(.review, viewed: true, sequence: 6)
    a.apply(.agent("codex", .done), viewed: false, sequence: 7)
    XCTAssertEqual(a.status, .idle)
    XCTAssertFalse(a.needsAttention)
    a.apply(.exit, viewed: false, sequence: 8)
    XCTAssertNil(a.status)
  }

  func testReviewOnlyIdlesCompletedWork() {
    var attention = PaneAttention()
    attention.apply(.agent("codex", .done), viewed: false, sequence: 1)
    XCTAssertEqual(attention.status, .done)
    attention.apply(.review, viewed: true, sequence: 2)
    XCTAssertEqual(attention.status, .idle)
    XCTAssertEqual(attention.completion, .reviewed)
    attention.apply(.agent("codex", .working), viewed: false, sequence: 3)
    attention.apply(.review, viewed: true, sequence: 4)
    XCTAssertEqual(attention.status, .working)
    XCTAssertNil(attention.completion)
    attention.apply(.agent("codex", .done), viewed: false, sequence: 5)
    XCTAssertEqual(attention.status, .done)
    XCTAssertTrue(attention.unread)
  }

  func testReviewKeepsWaitingActiveAndRepeatDoesNotRestoreUnread() {
    var attention = PaneAttention()
    attention.apply(.agent("codex", .needsInput), viewed: false, sequence: 1)
    XCTAssertTrue(attention.unread)

    attention.apply(.review, viewed: true, sequence: 2)
    attention.apply(.agent("codex", .needsInput), viewed: false, sequence: 3)
    XCTAssertFalse(attention.unread)
    XCTAssertTrue(attention.needsAttention)
    XCTAssertEqual(attention.order, 1)

    attention.apply(.agent("claude", .idle), viewed: false, sequence: 4)
    XCTAssertEqual(attention.agent, "claude")
    XCTAssertNil(attention.order)
  }

  func testOscReplacesBoundedPayloadAndSurvivesAgentExit() {
    var attention = PaneAttention()
    attention.apply(.osc("initial", "message"), viewed: false, sequence: 1)
    let title = String(repeating: "🛠️", count: 257)
    let body = String(repeating: "b", count: 257)
    attention.apply(.osc(title, body), viewed: false, sequence: 2)
    attention.apply(.agent("codex", .done), viewed: false, sequence: 3)
    attention.apply(.exit, viewed: false, sequence: 4)
    XCTAssertEqual(attention.notificationTitle, String(title.prefix(256)))
    XCTAssertEqual(attention.notificationBody, String(body.prefix(256)))
    XCTAssertNil(attention.agent)
    XCTAssertTrue(attention.unread)
    XCTAssertEqual(attention.order, 1)

    attention.apply(.osc("viewed", "message"), viewed: true, sequence: 5)
    XCTAssertNil(attention.notificationTitle)
    XCTAssertNil(attention.notificationBody)
    XCTAssertNil(attention.order)
  }
}
