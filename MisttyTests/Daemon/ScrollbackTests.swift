import XCTest

final class ScrollbackTests: XCTestCase {
    private func restoredRows(lines: Int? = nil) throws -> [Substring] {
        let output = (1...10_024).map { "row-\($0)" }.joined(separator: "\r\n")
        var request: [String: Any] = [
            "chunks": [Data(output.utf8).base64EncodedString(), ""]
        ]
        if let lines { request["scrollbackLines"] = lines }
        let result = try DaemonFixture.run(JSONSerialization.data(withJSONObject: request),
                                           as: DaemonFixture.Response.self)
        XCTAssertEqual(result.deferred, [false])
        return result.text.split(separator: "\n")
    }

    func testFullSnapshotRetainsTenThousandHistoryRows() throws {
        let rows = try restoredRows()
        XCTAssertEqual(rows.count, 10_000 + 24)
        XCTAssertTrue(rows.enumerated().allSatisfy { index, row in
            row == "row-\(index + 1)"
        })
    }

    func testLineLimitTruncatesOldestHistory() throws {
        let rows = try restoredRows(lines: 1_000)
        XCTAssertGreaterThan(rows.count, 24)
        XCTAssertLessThanOrEqual(rows.count, 1_000 + 24)
        XCTAssertTrue(rows.enumerated().allSatisfy { index, row in
            row == "row-\(10_025 - rows.count + index)"
        })
    }
}
