import Darwin
import XCTest

@testable import Mistty
@testable import MisttyShared

@MainActor
final class AgentLaunchTests: XCTestCase {
  func testLateCallback() {
    let first = PaneIdentity(id: 4, instance: UUID())
    let restored = PaneIdentity(id: 4, instance: UUID())
    let launch = AgentLaunch(identity: first, generation: UUID(), pid: 42)
    XCTAssertFalse(launch.accepts(restored, generation: launch.generation))
    XCTAssertFalse(launch.accepts(first, generation: UUID()))
    XCTAssertTrue(launch.accepts(first, generation: launch.generation))
  }

  func testReplacementAndAbnormalExit() async throws {
    let (store, pane, service) = fixture()
    store.record(.osc("Notice", "Pending"), paneID: pane.id, viewed: false)
    let first = try sleepingProcess()
    defer { stop(first) }
    let second = try sleepingProcess()
    defer { stop(second) }

    let firstLaunch = try XCTUnwrap(
      pane.registerAgent(pid: first.processIdentifier, agent: "claude", store: store))
    XCTAssertNil(pane.attention.status)
    let firstReport = await request(
      "reportAgent", launch: firstLaunch, extra: ["status": "done"], service: service)
    XCTAssertNil(firstReport)
    XCTAssertEqual(pane.attention.status, .done)

    let secondLaunch = try XCTUnwrap(
      pane.registerAgent(pid: second.processIdentifier, agent: "codex", store: store))
    XCTAssertNotEqual(secondLaunch.generation, firstLaunch.generation)
    XCTAssertNil(pane.attention.status)
    XCTAssertEqual(pane.attention.notificationTitle, "Notice")

    let secondReport = await request(
      "reportAgent", launch: secondLaunch, extra: ["status": "working"], service: service)
    XCTAssertNil(secondReport)
    XCTAssertEqual(pane.attention.agent, "codex")
    let replay = await request(
      "registerAgent", launch: firstLaunch,
      extra: ["pid": first.processIdentifier, "agent": "claude"],
      service: service, expectedMessage: "registerAgent does not accept generation")
    XCTAssertEqual(replay, .invalidArgument)
    XCTAssertEqual(pane.agentLaunch?.launch.generation, secondLaunch.generation)
    let staleReport = await request(
      "reportAgent", launch: firstLaunch, extra: ["status": "done"], service: service)
    XCTAssertEqual(staleReport, .invalidArgument)
    stop(first)
    let staleEnd = await request("endAgent", launch: firstLaunch, service: service)
    XCTAssertEqual(staleEnd, .invalidArgument)
    XCTAssertEqual(pane.attention.status, .working)

    XCTAssertEqual(kill(second.processIdentifier, SIGKILL), 0)
    second.waitUntilExit()
    XCTAssertEqual(second.terminationReason, .uncaughtSignal)
    XCTAssertEqual(second.terminationStatus, SIGKILL)

    let deadline = ContinuousClock.now + .seconds(2)
    while pane.agentLaunch != nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(pane.agentLaunch)
    XCTAssertNil(pane.attention.status)
    XCTAssertEqual(pane.attention.notificationTitle, "Notice")

    let lateReport = await request(
      "reportAgent", launch: secondLaunch, extra: ["status": "done"], service: service)
    XCTAssertEqual(lateReport, .invalidArgument)
  }

  func testManualLaunchSurvivesLeaderExitUntilGroupLeavesForeground() async throws {
    let (store, pane, _) = fixture()
    let leader = try sleepingProcess()
    defer { stop(leader) }
    var groupIsForeground = true
    let firstCheck = XCTestExpectation(description: "check foreground group after leader exit")
    var checkedGroup = false

    let launch = try XCTUnwrap(pane.registerAgent(
      pid: leader.processIdentifier, agent: "manual", store: store,
      manualGroupIsForeground: {
        if !checkedGroup {
          checkedGroup = true
          firstCheck.fulfill()
        }
        return groupIsForeground
      }))
    store.record(.agent("manual", .needsInput), paneID: pane.id, viewed: false)

    stop(leader)
    await fulfillment(of: [firstCheck], timeout: 2)
    XCTAssertEqual(pane.agentLaunch?.launch.generation, launch.generation)
    XCTAssertEqual(pane.attention.status, .needsInput)

    groupIsForeground = false
    let deadline = ContinuousClock.now + .seconds(2)
    while pane.agentLaunch != nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(pane.agentLaunch)
    XCTAssertNil(pane.attention.status)
  }

  func testManualLaunchCanStartAfterLeaderExit() throws {
    let (store, pane, _) = fixture()
    let leader = try sleepingProcess()
    stop(leader)
    defer { pane.releaseResources() }

    let launch = try XCTUnwrap(pane.registerAgent(
      pid: leader.processIdentifier, agent: "manual", store: store,
      manualGroupIsForeground: { true }))
    XCTAssertFalse(launch.isAlive)
    XCTAssertEqual(pane.agentLaunch?.launch.generation, launch.generation)
  }

  func testManualGroupWatchCancelsWhenLaunchIsReplaced() async throws {
    let (store, pane, _) = fixture()
    let leader = try sleepingProcess()
    defer { stop(leader) }
    let replacement = try sleepingProcess()
    defer { stop(replacement) }
    let firstCheck = XCTestExpectation(description: "check foreground group after leader exit")
    let staleCheck = XCTestExpectation(description: "probe after replacement")
    staleCheck.isInverted = true
    var checkedGroup = false

    _ = try XCTUnwrap(pane.registerAgent(
      pid: leader.processIdentifier, agent: "manual", store: store,
      manualGroupIsForeground: {
        if checkedGroup {
          staleCheck.fulfill()
          return false
        }
        checkedGroup = true
        firstCheck.fulfill()
        return true
      }))
    stop(leader)
    await fulfillment(of: [firstCheck], timeout: 2)

    let launch = try XCTUnwrap(
      pane.registerAgent(pid: replacement.processIdentifier, agent: "codex", store: store))
    store.record(.agent("codex", .working), paneID: pane.id, viewed: false)
    await fulfillment(of: [staleCheck], timeout: 0.6)

    XCTAssertEqual(pane.agentLaunch?.launch.generation, launch.generation)
    XCTAssertEqual(pane.attention.status, .working)
  }

  func testMatchingEndAndRelease() async throws {
    let (store, pane, service) = fixture()
    let process = try sleepingProcess()
    defer { stop(process) }

    let first = try XCTUnwrap(
      pane.registerAgent(pid: process.processIdentifier, agent: "codex", store: store))
    let report = await request("reportAgent", launch: first, extra: ["status": "working"], service: service)
    XCTAssertNil(report)
    let end = await request("endAgent", launch: first, service: service)
    XCTAssertNil(end)
    XCTAssertNil(pane.agentLaunch)
    XCTAssertNil(pane.attention.status)

    let replay = await request(
      "registerAgent", launch: first, extra: ["pid": process.processIdentifier, "agent": "codex"],
      service: service, expectedMessage: "registerAgent does not accept generation")
    XCTAssertEqual(replay, .invalidArgument)
    XCTAssertNil(pane.agentLaunch)
    let staleReport = await request(
      "reportAgent", launch: first, extra: ["status": "working"], service: service)
    XCTAssertEqual(staleReport, .invalidArgument)

    let second = try XCTUnwrap(
      pane.registerAgent(pid: process.processIdentifier, agent: "codex", store: store))
    XCTAssertNotEqual(second.generation, first.generation)
    let staleEnd = await request("endAgent", launch: first, service: service)
    XCTAssertEqual(staleEnd, .invalidArgument)
    XCTAssertEqual(pane.agentLaunch?.launch.generation, second.generation)
    pane.releaseResources()
    XCTAssertNil(pane.agentLaunch)
    let lateReport = await request("reportAgent", launch: second, extra: ["status": "done"], service: service)
    XCTAssertEqual(lateReport, .invalidArgument)
  }

  func testInvalidIPCParametersDoNotMutateState() async throws {
    let (store, pane, service) = fixture()
    let process = try sleepingProcess()
    defer { stop(process) }
    let launch = try XCTUnwrap(
      pane.registerAgent(pid: process.processIdentifier, agent: "codex", store: store))

    for extra in [
      ["paneId": true, "status": "working"],
      ["paneId": 0, "status": "working"],
      ["instance": UUID().uuidString, "status": "working"],
      ["instance": "invalid", "status": "working"],
      ["generation": "invalid", "status": "working"],
      ["status": "busy"],
      ["status": 2],
      [:],
    ] as [[String: Any]] {
      let error = await request("reportAgent", launch: launch, extra: extra, service: service)
      XCTAssertEqual(error, .invalidArgument, "\(extra)")
      XCTAssertNil(pane.attention.status)
    }

    for method in ["reportAgent", "endAgent"] {
      let error = await request(
        method, launch: launch, extra: ["status": "working"], service: service,
        includeGeneration: false, expectedMessage: "Expected agent launch generation")
      XCTAssertEqual(error, .invalidArgument)
    }

    let nullGeneration = await request(
      "registerAgent", launch: launch,
      extra: ["pid": process.processIdentifier, "agent": "codex", "generation": NSNull()],
      service: service, expectedMessage: "registerAgent does not accept generation")
    XCTAssertEqual(nullGeneration, .invalidArgument)

    for extra in [
      ["pid": true, "agent": "codex"],
      ["pid": -1, "agent": "codex"],
      ["pid": Int.max, "agent": "codex"],
      ["pid": process.processIdentifier, "agent": " "],
      ["pid": process.processIdentifier, "agent": 1],
    ] as [[String: Any]] {
      let error = await request(
        "registerAgent", launch: launch, extra: extra, service: service, includeGeneration: false,
        expectedMessage: "Expected a positive pid and agent name")
      XCTAssertEqual(error, .invalidArgument, "\(extra)")
      XCTAssertEqual(pane.agentLaunch?.launch.generation, launch.generation)
    }
  }

  private func fixture() -> (WindowsStore, MisttyPane, MisttyIPCService) {
    let store = WindowsStore()
    let window = store.createWindow()
    let session = window.createSession(name: "test", directory: URL(fileURLWithPath: "/tmp"))
    return (store, session.activeTab!.activePane!, MisttyIPCService(windowsStore: store))
  }

  private func sleepingProcess() throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    return process
  }

  private func stop(_ process: Process) {
    if process.isRunning {
      kill(process.processIdentifier, SIGKILL)
      process.waitUntilExit()
    }
  }

  private func request(
    _ method: String, launch: AgentLaunch, extra: [String: Any] = [:], service: MisttyIPCService,
    includeGeneration: Bool = true, expectedMessage: String? = nil
  ) async -> MisttyIPC.ErrorCode? {
    var params: [String: Any] = [
      "paneId": launch.identity.id,
      "instance": launch.identity.instance.uuidString,
    ]
    if includeGeneration {
      params["generation"] = launch.generation.uuidString
    }
    return await withCheckedContinuation { continuation in
      IPCListener.dispatch(
        service: service, method: method, params: params.merging(extra) { _, extra in extra }
      ) { data, error in
        if let error {
          let nsError = error as NSError
          XCTAssertEqual(nsError.domain, MisttyIPC.errorDomain)
          XCTAssertNil(data)
          if let expectedMessage {
            XCTAssertEqual(nsError.localizedDescription, expectedMessage)
          }
          continuation.resume(returning: MisttyIPC.ErrorCode(rawValue: nsError.code))
        } else {
          XCTAssertEqual(data, Data("{}".utf8))
          continuation.resume(returning: nil)
        }
      }
    }
  }
}
