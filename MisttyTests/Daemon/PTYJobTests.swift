import XCTest

final class PTYJobTests: XCTestCase {
    struct Report: Decodable {
        let foregroundGroup: Int32
        let shellPID: Int32
        let childGroup: Int32
        let returnedGroup: Int32
        let stty: String
        let tty: String
        let exitEvents: [Int32]
        let openMastersAfterClose: Int
        let reaped: Bool
        let failedExec: Bool
        let failedDirectory: Bool
        let detachedWriterCompleted: Bool
        let graceful, escalated, backgroundSurvived: Bool
        let explicitCloseReaped: Bool
        let heldSlaveReaped: Bool
        let fullInputDelivered: Bool
        let resizeRejected: Bool
        let writerFailed: Bool
    }

    func testControllingTTYAndExit() throws {
        let job = try DaemonFixture.ptyProbe()
        let afterResize = job
        XCTAssertTrue(job.tty.hasPrefix("/dev/ttys"))
        XCTAssertEqual(job.foregroundGroup, job.shellPID)
        XCTAssertGreaterThan(job.childGroup, 0)
        XCTAssertNotEqual(job.childGroup, job.shellPID)
        XCTAssertEqual(job.returnedGroup, job.shellPID)
        XCTAssertEqual(afterResize.stty, "32 100")
        XCTAssertEqual(job.exitEvents, [17])
        XCTAssertEqual(job.openMastersAfterClose, 0)
        XCTAssertTrue(job.reaped)
        XCTAssertTrue(job.failedExec)
        XCTAssertTrue(job.failedDirectory)
        XCTAssertTrue(job.detachedWriterCompleted)
        XCTAssertTrue(job.graceful)
        XCTAssertTrue(job.escalated)
        XCTAssertTrue(job.backgroundSurvived)
        XCTAssertTrue(job.explicitCloseReaped)
        XCTAssertTrue(job.heldSlaveReaped)
        XCTAssertTrue(job.fullInputDelivered)
        XCTAssertTrue(job.resizeRejected)
        XCTAssertTrue(job.writerFailed)
    }
}
