import AppKit
import MisttyShared
import SwiftUI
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

  func testReviewAcceptsFunctionKeyMenuShortcuts() throws {
    let functionKeys = [
      NSF1FunctionKey, NSF2FunctionKey, NSF3FunctionKey, NSF4FunctionKey,
      NSF5FunctionKey, NSF6FunctionKey, NSF7FunctionKey, NSF8FunctionKey,
      NSF9FunctionKey, NSF10FunctionKey, NSF11FunctionKey, NSF12FunctionKey,
    ]
    for (index, functionKey) in functionKeys.enumerated() {
      let config = try MisttyConfig.parse("[shortcuts]\nnext_attention = \"cmd+shift+f\(index + 1)\"")
      let chord = try XCTUnwrap(config.shortcuts.primary(for: .nextAttention))
      let scalar = try XCTUnwrap(UnicodeScalar(Int(functionKey)))
      let (key, modifiers) = chord.swiftUI()
      XCTAssertEqual(key, KeyEquivalent(Character(scalar)))
      XCTAssertEqual(modifiers, [.command, .shift])
    }
  }

  @MainActor
  func testReviewRequiresKeyTerminalWindow() {
    let store = WindowsStore()
    let window = store.createWindow()
    store.activeWindow = window
    let router = WindowCommandRouter(windowsStore: store)
    var received: [WindowCommand] = []
    router.register(windowID: window.id) { received.append($0) }

    router.dispatch(.nextAttention)
    NotificationCenter.default.post(name: .misttyNextAttention, object: nil)
    router.dispatch(.nextTab)

    XCTAssertEqual(received, [.nextTab])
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
