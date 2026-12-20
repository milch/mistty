import Foundation
import MisttyShared
import XCTest

final class DaemonRecoveryTests: XCTestCase {
    func testEmptyOwnerAndLostDaemon() throws {
        struct Report: Decodable {
            let unansweredCheckpoint: Data
            let original: Data
            let old: PaneIdentity
            let restored: PaneIdentity
            let liveResumeCount: Int
            let required, choose, restoredOnce, liveWins, reopened: Bool
        }
        let liveEmpty = Recovery.decide(owner: .live, checkpoint: .empty, intent: .GUI)
        let bareStart = Recovery.decide(owner: .missing, checkpoint: .populated, intent: .CLI)
        let report = try DaemonFixture.run(Data(#"{"chunks":[],"recovery":true}"#.utf8), as: Report.self)
        let unansweredCheckpoint = report.unansweredCheckpoint, original = report.original
        let restored = report.restored, old = report.old, liveResumeCount = report.liveResumeCount
        XCTAssertEqual(liveEmpty, .attach)
        XCTAssertEqual(bareStart, .recoveryRequired)
        XCTAssertEqual(unansweredCheckpoint, original)
        XCTAssertEqual(restored.id, old.id)
        XCTAssertNotEqual(restored.instance, old.instance)
        XCTAssertEqual(liveResumeCount, 0)
        XCTAssertTrue(report.required)
        XCTAssertTrue(report.choose)
        XCTAssertTrue(report.restoredOnce)
        XCTAssertTrue(report.liveWins)
        XCTAssertTrue(report.reopened)
    }

    func testProtectedStarts() {
        for intent in [StartIntent.GUI, .CLI, .fresh, .restore] {
            for state in [CheckpointState.absent, .empty, .populated, .invalid] {
                XCTAssertEqual(Recovery.decide(owner: .live, checkpoint: state, intent: intent), .attach)
                XCTAssertEqual(Recovery.decide(owner: .uncertain, checkpoint: state, intent: intent), .refuse)
            }
            XCTAssertEqual(Recovery.decide(owner: .missing, checkpoint: .invalid, intent: intent), .refuse)
        }
        XCTAssertEqual(Recovery.decide(owner: .missing, checkpoint: .absent, intent: .GUI), .import)
        XCTAssertEqual(Recovery.decide(owner: .missing, checkpoint: .absent, intent: .CLI), .initialize)
        XCTAssertEqual(Recovery.decide(owner: .missing, checkpoint: .empty, intent: .GUI), .initialize)
        XCTAssertEqual(Recovery.decide(owner: .missing, checkpoint: .populated, intent: .GUI), .choose)
    }

    func testInvalidImportDoesNotPublishOrLaunch() throws {
        let model = WorkspaceModel()
        let duplicate = WindowSnapshot(id: 1, sessions: [], activeSessionID: nil)
        let unknown = try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(#"{"version":42}"#.utf8))
        let collisions = WorkspaceSnapshot(version: 2, windows: [duplicate, duplicate], activeWindowID: nil)
        for snapshot in [unknown, collisions] {
            XCTAssertThrowsError(try model.restore(snapshot) { _ in XCTFail("Invalid import reached launch") })
            XCTAssertEqual(model.revision, 0)
        }
    }

    func testOversizedImportNeverRunsResumeCommand() throws {
        let request = Data(#"{"chunks":[],"oversizedImport":true}"#.utf8)
        let checks = try DaemonFixture.run(request, as: [String: Bool].self)
        for key in ["rejected", "noLaunch", "sizeBeforeSpawn", "noCheckpoint", "noPublication", "discarded", "retry",
                    "waitForListener"] {
            XCTAssertEqual(checks[key], true, key)
        }
    }

    func testColdJobsAndRecentWindow() throws {
        let checks = try DaemonFixture.run(Data(#"{"chunks":[],"coldJobs":true}"#.utf8), as: [String: Bool].self)
        for key in ["import", "claude", "codex", "completion", "cwd", "allowlist", "ids", "pending", "bound"] {
            XCTAssertEqual(checks[key], true, key)
        }
    }

    func testCheckpointWrites() throws {
        let checks = try DaemonFixture.run(Data(#"{"chunks":[],"checkpoint":true}"#.utf8), as: [String: Bool].self)
        for key in ["partial", "unknown", "unsafe", "migration", "interrupted", "fresh", "private", "empty", "conflict",
                    "stillLive", "metadata", "closed", "exitRetry", "late", "isolated", "privacy", "noImport"] {
            XCTAssertEqual(checks[key], true, key)
        }
    }
}
