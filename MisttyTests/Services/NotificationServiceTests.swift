import XCTest

@testable import Mistty

final class NotificationServiceTests: XCTestCase {
  @MainActor
  func testBannerTargetRejectsLegacyPayloadAndRestoredPane() {
    let store = WindowsStore()
    let tab = store.createWindow()
      .createSession(name: "Build", directory: URL(fileURLWithPath: "/tmp")).activeTab!
    let pane = tab.activePane!
    let instance = pane.identity.instance.uuidString
    XCTAssertEqual(NotificationService.bannerTarget(paneID: pane.id, paneInstance: instance, in: store), pane.id)
    XCTAssertNil(NotificationService.bannerTarget(paneID: pane.id, paneInstance: nil, in: store))
    XCTAssertNil(NotificationService.bannerTarget(paneID: pane.id, paneInstance: "invalid", in: store))

    let restored = WindowsStore()
    restored.restore(from: store.takeSnapshot(), config: MisttyConfig.current.restore)
    for state in restored.pendingRestoreStates {
      restored.registerRestoredWindow(state)
    }

    XCTAssertNotNil(restored.pane(byId: pane.id))
    XCTAssertNil(NotificationService.bannerTarget(paneID: pane.id, paneInstance: instance, in: restored))
  }

  func test_resolveTitle_usesRawTitleWhenPresent() {
    let result = resolveNotificationTitle(
      rawTitle: "Build finished", processTitle: "zsh", sessionLabel: "myproj")
    XCTAssertEqual(result, "Build finished")
  }

  func test_resolveTitle_fallsBackToProcessTitle() {
    let result = resolveNotificationTitle(
      rawTitle: "", processTitle: "nvim", sessionLabel: "myproj")
    XCTAssertEqual(result, "nvim")
  }

  func test_resolveTitle_fallsBackToSessionLabel() {
    let result = resolveNotificationTitle(
      rawTitle: "", processTitle: nil, sessionLabel: "myproj")
    XCTAssertEqual(result, "myproj")
  }

  func test_resolveTitle_fallsBackToMisttyWhenAllEmpty() {
    let result = resolveNotificationTitle(
      rawTitle: "", processTitle: nil, sessionLabel: "")
    XCTAssertEqual(result, "Mistty")
  }

  func test_resolveTitle_treatsWhitespaceOnlyAsEmpty() {
    let result = resolveNotificationTitle(
      rawTitle: "   ", processTitle: "  ", sessionLabel: "myproj")
    XCTAssertEqual(result, "myproj")
  }

  func test_resolveTitle_treatsWhitespaceSessionLabelAsMistty() {
    let result = resolveNotificationTitle(
      rawTitle: "", processTitle: nil, sessionLabel: "   ")
    XCTAssertEqual(result, "Mistty")
  }

  func test_isUserViewingTab_allTrue() {
    XCTAssertTrue(
      isUserViewingTab(
        appActive: true, windowActive: true, sessionActive: true, tabActive: true))
  }

  func test_isUserViewingTab_appBackgrounded() {
    XCTAssertFalse(
      isUserViewingTab(
        appActive: false, windowActive: true, sessionActive: true, tabActive: true))
  }

  func test_isUserViewingTab_differentWindow() {
    XCTAssertFalse(
      isUserViewingTab(
        appActive: true, windowActive: false, sessionActive: true, tabActive: true))
  }

  func test_isUserViewingTab_differentSession() {
    XCTAssertFalse(
      isUserViewingTab(
        appActive: true, windowActive: true, sessionActive: false, tabActive: true))
  }

  func test_isUserViewingTab_differentTab() {
    XCTAssertFalse(
      isUserViewingTab(
        appActive: true, windowActive: true, sessionActive: true, tabActive: false))
  }

  func test_clampNotificationText_passesShortTextThrough() {
    XCTAssertEqual(clampNotificationText("build done"), "build done")
  }

  func test_clampNotificationText_capsLongText() {
    let long = String(repeating: "x", count: 10_000)
    XCTAssertEqual(clampNotificationText(long).count, 256)
  }
}
