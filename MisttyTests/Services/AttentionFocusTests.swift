import XCTest

@testable import Mistty

final class AttentionFocusTests: XCTestCase {
  func testJumpDoesNotReviewTransientSelection() {
    XCTAssertNil(AttentionFocus.reviewable(selected: 1, responder: 1, target: 2))
    XCTAssertNil(AttentionFocus.reviewable(selected: 2, responder: 1, target: 2))
    XCTAssertEqual(AttentionFocus.reviewable(selected: 2, responder: 2, target: 2), 2)
    XCTAssertNil(AttentionFocus.reviewable(selected: 2, responder: nil, target: nil))
  }
}
