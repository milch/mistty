import XCTest

@testable import Mistty
@testable import MisttyShared

@MainActor
final class PaneStatusTests: XCTestCase {
  func testOldReplyAndWireValues() throws {
    let old = try JSONDecoder().decode(PaneResponse.self, from: Data(#"{"id":1,"window":2}"#.utf8))
    XCTAssertNil(old.status)
    let window = try JSONDecoder().decode(WindowResponse.self, from: Data(#"{"id":1,"sessionCount":2}"#.utf8))
    XCTAssertNil(window.attentionCount)
    XCTAssertEqual(window.formatRow().last, "-")
    XCTAssertEqual(AgentStatus.needsInput.rawValue, "needs-input")
    XCTAssertNil(AgentStatus(rawValue: "busy"))
  }

  func testGetAndListReportReviewedWaitingPane() async {
    let store = WindowsStore()
    let tab = store.createWindow().createSession(
      name: "test", directory: URL(fileURLWithPath: "/tmp")).activeTab!
    let pane = tab.activePane!
    let service = MisttyIPCService(windowsStore: store)

    store.record(.agent("manual", .needsInput), paneID: pane.id, viewed: false)
    store.record(.review, paneID: pane.id, viewed: true)

    let parent = XCTestExpectation(description: "reviewed waiting pane still needs attention")
    service.getTab(id: tab.id) { data, error in
      defer { parent.fulfill() }
      XCTAssertNil(error)
      let row = data.flatMap { try? JSONDecoder().decode(TabResponse.self, from: $0) }
      XCTAssertEqual(row?.attentionCount, 1)
    }

    let get = XCTestExpectation(description: "get waiting pane")
    service.getPane(id: pane.id) { data, error in
      defer { get.fulfill() }
      XCTAssertNil(error)
      let reply = data.flatMap { try? JSONDecoder().decode(PaneResponse.self, from: $0) }
      XCTAssertEqual(reply?.agent, "manual")
      XCTAssertEqual(reply?.status, .needsInput)
      XCTAssertEqual(reply?.needsAttention, true)
      XCTAssertEqual(reply?.unread, false)
    }

    let list = XCTestExpectation(description: "list waiting pane")
    service.listPanes(tabId: tab.id) { data, error in
      defer { list.fulfill() }
      XCTAssertNil(error)
      let replies = data.flatMap { try? JSONDecoder().decode([PaneResponse].self, from: $0) }
      XCTAssertEqual(replies?.map(\.id), [pane.id])
      XCTAssertEqual(replies?.first?.status, .needsInput)
      XCTAssertEqual(replies?.first?.needsAttention, true)
      XCTAssertEqual(replies?.first?.unread, false)
    }

    await fulfillment(of: [parent, get, list], timeout: 2)
  }

  func testStatusDispatchRejectsInvalidAndStaleTargets() async {
    let store = WindowsStore()
    let pane = store.createWindow().createSession(
      name: "test", directory: URL(fileURLWithPath: "/tmp")).activeTab!.activePane!
    let service = MisttyIPCService(windowsStore: store)
    let cases: [(params: [String: Any], code: MisttyIPC.ErrorCode)] = [
      (["paneId": 0, "status": "working"], .invalidArgument),
      (["paneId": true, "status": "working"], .invalidArgument),
      (["paneId": pane.id, "status": "busy"], .invalidArgument),
      (["paneId": pane.id, "status": "working", "instance": "invalid"], .invalidArgument),
      (["paneId": pane.id, "status": "working", "instance": UUID().uuidString], .invalidArgument),
      (["paneId": Int.max, "status": "working"], .entityNotFound),
    ]
    for (params, code) in cases {
      let rejected = XCTestExpectation(description: "reject \(params)")
      IPCListener.dispatch(service: service, method: "setPaneStatus", params: params) { data, error in
        XCTAssertNil(data)
        XCTAssertEqual((error as NSError?)?.code, code.rawValue)
        rejected.fulfill()
      }
      await fulfillment(of: [rejected], timeout: 2)
    }
    XCTAssertNil(pane.attention.status)
  }
}
