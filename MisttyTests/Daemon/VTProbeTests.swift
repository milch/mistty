import XCTest

final class VTProbeTests: XCTestCase {
    func testTerminalReportsSizeAndSchemeBeforeAndAfterSnapshot() throws {
        let query = Data("\u{1b}[18t\u{1b}[14t\u{1b}[16t\u{1b}[?996n".utf8)
        let result = try DaemonFixture.probe([query, query])
        XCTAssertEqual(result.replies.joined(),
            "\u{1b}[8;24;80t\u{1b}[4;480;800t\u{1b}[6;20;10t\u{1b}[?997;1n" +
            "\u{1b}[8;30;90t\u{1b}[4;600;900t\u{1b}[6;20;10t\u{1b}[?997;1n")
    }

    func testContinuationAndReply() throws {
        let character = Data("界".utf8)
        let restored = try DaemonFixture.probe([
            Data("A".utf8) + character.prefix(1),
            character.dropFirst() + Data("B\u{1b}]2;ready".utf8),
            Data("\u{7}\u{1b}[6n".utf8)
        ])
        XCTAssertEqual(restored.text, "A界B")
        XCTAssertEqual(restored.titleEvents, ["ready"])
        XCTAssertEqual(restored.replies, ["\u{1b}[1;5R"])
        XCTAssertEqual(restored.deferred, [false, false])
    }

    func testContinuationLimitDefersUntilGround() throws {
        let restored = try DaemonFixture.probe([
            Data("\u{1b}]2;too long".utf8), Data("\u{7}A".utf8), Data("B".utf8)
        ], limit: 5)
        XCTAssertEqual(restored.deferred, [true, false])
        XCTAssertEqual(restored.titleEvents, ["too long"])
        XCTAssertEqual(restored.text, "AB")
    }

    func testEscapeEndsTitleAndStartsNextTitle() throws {
        let pair = "\u{1b}]2;first\u{1b}]2;second\u{7}"
        let restored = try DaemonFixture.probe([Data(pair.utf8)])
        XCTAssertEqual(restored.titleEvents, ["first", "second"])
    }

    func testMultipleTitlesInLargeFrame() throws {
        let pair = "\u{1b}]2;first\u{7}\u{1b}]2;second\u{1b}\\"
        let restored = try DaemonFixture.probe([Data(String(repeating: pair, count: 5000).utf8)])
        XCTAssertEqual(restored.titleEvents.count, 10000)
        XCTAssertEqual(Array(restored.titleEvents.prefix(2)), ["first", "second"])
    }
}
