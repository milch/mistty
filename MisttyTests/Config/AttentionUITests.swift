import MisttyShared
import XCTest

@testable import Mistty

final class AttentionUITests: XCTestCase {
  func testOptionalToolbar() throws {
    XCTAssertTrue(try MisttyConfig.parse("").ui.showAttentionToolbar)
    XCTAssertFalse(try MisttyConfig.parse("[ui]\nshow_attention_toolbar=false").ui.showAttentionToolbar)
    XCTAssertFalse(AttentionToolbar.visible(enabled: false, tracked: 2, pending: 1))
    XCTAssertFalse(AttentionToolbar.visible(enabled: true, tracked: 0, pending: 0))
    XCTAssertTrue(AttentionToolbar.visible(enabled: true, tracked: 0, pending: 1))
    XCTAssertTrue(AttentionToolbar.visible(enabled: true, tracked: 1, pending: 0))
    XCTAssertEqual(ShortcutAction.defaults[.nextAttention], [Chord("cmd+shift+j")!])
  }

  func testDisabledToolbarAndRemappedReviewRoundTrip() throws {
    let config = try MisttyConfig.parse("""
      [ui]
      show_attention_toolbar = false

      [shortcuts]
      next_attention = "cmd+shift+u"
      """)
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("mistty-attention-ui-\(UUID().uuidString).toml")
    defer { try? FileManager.default.removeItem(at: tempURL) }
    try config.save(to: tempURL)

    let loaded = try MisttyConfig.loadThrowing(from: tempURL)
    XCTAssertFalse(loaded.ui.showAttentionToolbar)
    XCTAssertEqual(loaded.shortcuts.primary(for: .nextAttention), Chord("cmd+shift+u"))
  }
}
