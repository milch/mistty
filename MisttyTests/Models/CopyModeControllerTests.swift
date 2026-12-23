import GhosttyKit
import XCTest

@testable import Mistty

/// Fake terminal surface for driving `CopyModeController` without a live
/// libghostty surface. `rows` is the content grid; `readText`/`readRow`
/// slice it; binding actions and pin are recorded.
@MainActor
private final class FakeTerminalContent: TerminalContentReading {
  var rows: [String] = []
  var scrollbarState = ScrollbarState()
  var canReportAgentScroll = false
  private(set) var scrollReports: [Int] = []

  func reportAgentScroll(rows: Int) -> Bool {
    guard canReportAgentScroll else { return false }
    scrollReports.append(rows)
    return true
  }

  var cursor: (row: Int, col: Int)?
  var grid: (rows: Int, cols: Int)?
  private(set) var bindingActions: [String] = []
  private(set) var pinned = false

  func readRow(_ row: Int, pointTag: ghostty_point_tag_e) -> String? {
    guard row >= 0, row < rows.count else { return nil }
    return rows[row]
  }

  func readText(
    startRow: Int, startCol: Int, endRow: Int, endCol: Int,
    rectangle: Bool, pointTag: ghostty_point_tag_e
  ) -> String? {
    guard startRow >= 0, endRow < rows.count, startRow <= endRow else { return nil }
    if startRow == endRow {
      let chars = Array(rows[startRow])
      let s = min(startCol, chars.count), e = min(endCol + 1, chars.count)
      return s < e ? String(chars[s..<e]) : ""
    }
    var out: [String] = []
    for r in startRow...endRow {
      let chars = Array(rows[r])
      if r == startRow {
        out.append(String(chars[min(startCol, chars.count)...]))
      } else if r == endRow {
        out.append(String(chars[..<min(endCol + 1, chars.count)]))
      } else {
        out.append(rows[r])
      }
    }
    return out.joined(separator: "\n")
  }

  func viewportGridSize() -> (rows: Int, cols: Int)? { grid }
  func cursorPosition() -> (row: Int, col: Int)? { cursor }
  func runBindingAction(_ action: String) { bindingActions.append(action) }
  func pinViewport() { pinned = true }
}

@MainActor
final class CopyModeControllerTests: XCTestCase {
  private let controller = CopyModeController()

  private func agentViewport() -> FakeTerminalContent {
    let fake = FakeTerminalContent()
    fake.grid = (6, 40)
    fake.scrollbarState = ScrollbarState(total: 6, offset: 0, len: 6)
    fake.rows = ["newest", "answer", "text", "", "", "draft"]
    fake.canReportAgentScroll = true
    return fake
  }

  private let config = CopyModeController.Config(
    scrolloff: 0, hintAlphabet: "asdfghjkl", hintUppercaseAction: .open)

  @discardableResult
  private func press(
    _ key: Character, _ state: inout CopyModeState, _ fake: FakeTerminalContent,
    control: Bool = false
  ) -> CopyModeController.KeyResult {
    controller.handleKey(
      key: key, keyStr: String(key), keyCode: 0, modifiers: control ? .control : [],
      state: &state, config: config, reader: fake)
  }

  func testAgentJumpsPageUntilTheViewportStopsChanging() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("g", &state, fake)
    XCTAssertTrue(fake.scrollReports.isEmpty)
    press("g", &state, fake)
    XCTAssertEqual(state.cursorRow, 0)
    for reply in ["middle", "first", "first"] {
      fake.rows[0] = reply
      _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    }
    XCTAssertEqual(fake.scrollReports, [-6, -6, -6])
    XCTAssertNil(state.pendingRedraw)

    press("G", &state, fake)
    for reply in ["middle", "newest", "newest"] {
      fake.rows[0] = reply
      _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    }
    XCTAssertEqual(fake.scrollReports, [-6, -6, -6, 6, 6, 6])
    XCTAssertNil(state.pendingRedraw)
    XCTAssertEqual(state.cursorRow, 5)
    XCTAssertTrue(fake.bindingActions.isEmpty)
  }

  func testExitAfterPagingReturnsToAgentPrompt() async {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("u", &state, fake, control: true)
    fake.rows[0] = "older"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)

    let task = controller.scrollToBottom(reader: fake, after: state) { true }
    await task?.value

    XCTAssertEqual(fake.scrollReports, [-3, 6])
    XCTAssertEqual(fake.bindingActions, ["scroll_to_bottom"])
  }

  func testExitNeverPaginatesAnUntouchedOrUnfocusedAgent() async {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    let untouched = controller.scrollToBottom(reader: fake, after: state) { true }
    await untouched?.value
    XCTAssertTrue(fake.scrollReports.isEmpty)
    press("u", &state, fake, control: true)
    let unfocused = controller.scrollToBottom(reader: fake, after: state) { false }
    await unfocused?.value
    XCTAssertEqual(fake.scrollReports, [-3])
  }

  func testExitDuringUpwardJumpCanBeCancelledBeforeAnotherWheelReport() async {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("g", &state, fake)
    press("g", &state, fake)
    let task = controller.scrollToBottom(reader: fake, after: state) { true }
    task?.cancel()
    await task?.value
    XCTAssertEqual(fake.scrollReports, [-6])
  }

  func testNewMotionStopsJumpAndUsesTheLastRedrawnPage() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("g", &state, fake)
    press("g", &state, fake)
    press("V", &state, fake)
    fake.rows[0] = "interrupted here"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [-6])
    XCTAssertNil(state.pendingRedraw)
    XCTAssertEqual(controller.yankText(state, reader: fake), "interrupted here")
  }

  func testAgentJumpStopsIfMouseReportingEndsOrContentNeverSettles() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("G", &state, fake)
    fake.rows[0] = "new frame"
    fake.canReportAgentScroll = false
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [6])
    XCTAssertNil(state.pendingRedraw)

    fake.canReportAgentScroll = true
    press("G", &state, fake)
    for i in 0..<500 where state.pendingRedraw != nil {
      fake.rows[0] = "animation \(i)"
      _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    }
    XCTAssertNil(state.pendingRedraw)
  }

  func testCountedGStaysLocalAndVisualJumpsWaitForAgentRedraw() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("3", &state, fake)
    press("G", &state, fake)
    XCTAssertEqual(state.cursorRow, 2)
    press("V", &state, fake)
    press("g", &state, fake)
    press("g", &state, fake)
    XCTAssertEqual(fake.scrollReports, [-1])
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "newest\nanswer\ntext")
    press("V", &state, fake)
    fake.scrollbarState = ScrollbarState(total: 50, offset: 10, len: 6)
    press("g", &state, fake)
    press("g", &state, fake)
    XCTAssertEqual(fake.scrollbarState.offset, 0)
    press("G", &state, fake)
    XCTAssertEqual(fake.scrollbarState.offset, 44)
    XCTAssertEqual(fake.scrollReports, [-1])
  }

  func testEdgeMotionWaitsForRedrawBeforeSelectingOlderReply() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 1, cursorCol: 4)
    press("k", &state, fake)
    XCTAssertTrue(fake.scrollReports.isEmpty)
    press("k", &state, fake)
    XCTAssertEqual(fake.scrollReports, [-1])
    XCTAssertTrue(fake.bindingActions.isEmpty)
    press("V", &state, fake)
    XCTAssertFalse(state.isSelecting)

    fake.rows[0] = "old"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(state.cursorCol, 2)
    XCTAssertEqual(controller.yankText(state, reader: fake), "old")
    XCTAssertEqual(fake.scrollbarState.offset, 0)
    press("k", &state, fake)
    XCTAssertEqual(fake.scrollReports, [-1, -1])
    fake.rows = ["earlier", "old", "answer", "text", "", "draft"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "earlier\nold")
  }

  func testVisualPagingPreservesOffscreenLinesAndReversesAroundFixedPrompt() {
    let fake = agentViewport()
    fake.rows = ["header", "4", "5", "6", "7", "prompt"]
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 4)
    press("V", &state, fake)
    press("u", &state, fake, control: true)
    fake.rows = ["header", "2", "3", "4", "5", "prompt"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    fake.rows = ["header", "1", "2", "3", "4", "prompt"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [-1, -1])
    XCTAssertEqual(controller.yankText(state, reader: fake), "4\n5\n6\n7")
    press("j", &state, fake)
    fake.rows = ["header", "3", "4", "5", "6", "prompt"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports.last, 1)
    XCTAssertEqual(controller.yankText(state, reader: fake), "6\n7")
    press("V", &state, fake)
    press("V", &state, fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "6")
  }

  func testVisualPagingFromPromptStartsAtLastConversationLine() {
    let fake = agentViewport()
    fake.rows = ["4", "5", "6", "7", "", "draft"]
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 5)
    press("V", &state, fake)
    press("u", &state, fake, control: true)
    fake.rows = ["1", "2", "3", "4", "", "draft"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "4\n5\n6\n7")
  }

  func testVisualScrollKeepsSelectionAtBoundaryAndCancelsOnUnrelatedRedraw() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    press("V", &state, fake)
    press("k", &state, fake)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "newest")
    press("k", &state, fake)
    fake.rows = ["new", "unrelated", "frame", "", "", "draft"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertFalse(state.isSelecting)
    XCTAssertNil(controller.yankText(state, reader: fake))
  }

  func testVisualCharacterAndBlockYankAcrossAgentRedraw() {
    let fake = agentViewport()
    fake.rows = ["abc", "def", "ghi", "jkl", "mno", "pqr"]
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0, cursorCol: 1)
    press("v", &state, fake)
    press("L", &state, fake)
    press("j", &state, fake)
    fake.rows = ["def", "ghi", "jkl", "mno", "pqr", "stu"]
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "bc\ndef\nghi\njkl\nmno\npqr\ns")
    press("v", &state, fake, control: true)
    XCTAssertEqual(controller.yankText(state, reader: fake), "ab\nde\ngh\njk\nmn\npq\nst")
  }

  func testPagingRefreshesSearchEvenWhenRowCountIsUnchanged() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    state.searchQuery = "answer"
    controller.runSearch(&state, direction: .forward, reader: fake)
    press("u", &state, fake, control: true)
    XCTAssertEqual(fake.scrollReports, [-3])
    fake.rows[1] = "earlier"
    fake.rows[3] = "answer"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertNil(state.searchMatchIndex)
    press("n", &state, fake)
    XCTAssertEqual(state.cursorRow, 3)
    press("d", &state, fake, control: true)
    XCTAssertEqual(fake.scrollReports, [-3, 3])
  }

  func testUnchangedFrameAtBottomDoesNotRetryOrMoveCursor() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("j", &state, fake)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [1])
    XCTAssertEqual(state.cursorRow, 5)
    XCTAssertNil(state.pendingRedraw)
    XCTAssertEqual(fake.scrollbarState.offset, 0)
  }

  func testRepeatedPagingKeepsSelectionBehindBothRedraws() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    press("u", &state, fake, control: true)
    press("u", &state, fake, control: true)
    press("V", &state, fake)
    fake.rows[0] = "middle reply"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [-3, -3])
    XCTAssertFalse(state.isSelecting)
    fake.rows[0] = "first reply"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(controller.yankText(state, reader: fake), "first reply")
  }

  func testOneIgnoredWheelOnDirectionChangeIsRetriedOnlyOnce() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    press("k", &state, fake)
    fake.rows[0] = "earlier"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    press("L", &state, fake)
    press("j", &state, fake)
    press("V", &state, fake)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [-1, 1, 1])
    XCTAssertFalse(state.isSelecting)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertEqual(fake.scrollReports, [-1, 1, 1])
    XCTAssertTrue(state.isSelecting)
  }

  func testEscapeCancelsQueuedPaging() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    press("k", &state, fake)
    press("k", &state, fake)
    let result = controller.handleKey(
      key: "\u{1b}", keyStr: "\u{1b}", keyCode: 53, modifiers: [],
      state: &state, config: config, reader: fake)
    guard case .exit = result else { return XCTFail("Escape should exit immediately") }
    XCTAssertNil(state.pendingRedraw)
    XCTAssertEqual(fake.scrollReports, [-1])
  }

  func testHoldingKeyAtBoundaryDoesNotBuildUpDelayedScrolls() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    press("k", &state, fake)
    for _ in 0..<10 {
      _ = controller.handleKey(
        key: "k", keyStr: "k", keyCode: 40, modifiers: [], isRepeat: true,
        state: &state, config: config, reader: fake)
    }
    press("V", &state, fake)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertTrue(state.isSelecting)
    XCTAssertEqual(fake.scrollReports, [-1, -1])
  }

  func testHintPagingScansRedrawnRows() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40)
    press("Y", &state, fake)
    press("u", &state, fake, control: true)
    fake.rows[0] = "previous answer"
    _ = controller.finishRedraw(state: &state, config: config, reader: fake)
    XCTAssertTrue(state.hint?.matches.contains { $0.text == "previous answer" } == true)
    XCTAssertFalse(state.hint?.matches.contains { $0.text == "newest" } == true)
  }

  func testNativeHistoryWinsEvenAtTopAndNonAgentsStayLocal() {
    let fake = agentViewport()
    var state = CopyModeState(rows: 6, cols: 40, cursorRow: 0)
    fake.scrollbarState = ScrollbarState(total: 20, offset: 1, len: 6)
    press("k", &state, fake)
    press("k", &state, fake)
    XCTAssertEqual(fake.scrollbarState.offset, 0)
    XCTAssertTrue(fake.scrollReports.isEmpty)
    fake.scrollbarState.total = 6
    fake.canReportAgentScroll = false
    press("k", &state, fake)
    XCTAssertNil(state.pendingRedraw)
    XCTAssertEqual(fake.bindingActions, Array(repeating: "scroll_page_lines:-1", count: 3))
  }

  // MARK: - makeInitialState

  func test_makeInitialState_liveEdge_usesCursorPosition() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 10, cols: 40)
    fake.cursor = (row: 3, col: 5)
    fake.scrollbarState = ScrollbarState(total: 10, offset: 0, len: 10)  // maxOffset 0

    let state = controller.makeInitialState(reader: fake)

    XCTAssertEqual(state.rows, 10)
    XCTAssertEqual(state.cols, 40)
    XCTAssertEqual(state.cursorRow, 3)
    XCTAssertEqual(state.cursorCol, 5)
    XCTAssertTrue(fake.pinned, "entering copy mode must pin the viewport")
  }

  func test_makeInitialState_inScrollback_anchorsMidViewport() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 10, cols: 40)
    fake.cursor = (row: 9, col: 5)
    // total 100, len 10 → maxOffset 90; offset 0 < 90 ⇒ user is in scrollback.
    fake.scrollbarState = ScrollbarState(total: 100, offset: 0, len: 10)

    let state = controller.makeInitialState(reader: fake)

    XCTAssertEqual(state.cursorRow, 5, "scrollback entry anchors the cursor mid-viewport")
    XCTAssertEqual(state.cursorCol, 0)
  }

  // MARK: - scrollViewport

  func test_scrollViewport_clampsAtTop_andReturnsActualDelta() {
    let fake = FakeTerminalContent()
    fake.scrollbarState = ScrollbarState(total: 100, offset: 3, len: 10)
    var state = CopyModeState(rows: 10, cols: 40, cursorRow: 0, cursorCol: 0)

    let applied = controller.scrollViewport(&state, delta: -10, reader: fake)

    XCTAssertEqual(applied, -3, "scroll past the top clamps to the actual delta")
    XCTAssertEqual(fake.scrollbarState.offset, 0)
    XCTAssertEqual(fake.bindingActions, ["scroll_page_lines:-10"])
  }

  func test_scrollViewport_clampsAtBottom() {
    let fake = FakeTerminalContent()
    fake.scrollbarState = ScrollbarState(total: 100, offset: 88, len: 10)  // maxOffset 90
    var state = CopyModeState(rows: 10, cols: 40, cursorRow: 0, cursorCol: 0)

    let applied = controller.scrollViewport(&state, delta: 10, reader: fake)

    XCTAssertEqual(applied, 2)
    XCTAssertEqual(fake.scrollbarState.offset, 90)
  }

  func test_scrollViewport_adjustsAnchorByActualDelta() {
    let fake = FakeTerminalContent()
    fake.scrollbarState = ScrollbarState(total: 100, offset: 50, len: 10)
    var state = CopyModeState(rows: 10, cols: 40, cursorRow: 0, cursorCol: 0)
    state.anchor = (row: 20, col: 3)

    _ = controller.scrollViewport(&state, delta: 5, reader: fake)

    // anchor row shifts by -actualDelta (5): 20 → 15; col unchanged.
    XCTAssertEqual(state.anchor?.row, 15)
    XCTAssertEqual(state.anchor?.col, 3)
  }

  // MARK: - runSearch

  func test_runSearch_forward_landsOnNextMatch_withIndexAndTotal() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 5, cols: 40)
    fake.scrollbarState = ScrollbarState(total: 5, offset: 0, len: 5)
    fake.rows = ["foo", "bar foo", "xxx", "foo end", "zzz"]
    var state = CopyModeState(rows: 5, cols: 40, cursorRow: 0, cursorCol: 0)
    state.searchQuery = "foo"

    controller.runSearch(&state, direction: .forward, reader: fake)

    // Matches at (0,0), (1,4), (3,0). Forward from (0,0) skips the at-cursor
    // match and lands on (1,4).
    XCTAssertEqual(state.cursorRow, 1)
    XCTAssertEqual(state.cursorCol, 4)
    XCTAssertEqual(state.searchMatchTotal, 3)
    XCTAssertEqual(state.searchMatchIndex, 2)
  }

  func test_runSearch_reverse_wrapsToLastMatch() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 5, cols: 40)
    fake.scrollbarState = ScrollbarState(total: 5, offset: 0, len: 5)
    fake.rows = ["foo", "bar foo", "xxx", "foo end", "zzz"]
    var state = CopyModeState(rows: 5, cols: 40, cursorRow: 0, cursorCol: 0)
    state.searchQuery = "foo"

    controller.runSearch(&state, direction: .reverse, reader: fake)

    // Reverse from (0,0): no match strictly before → wrap to last (3,0).
    XCTAssertEqual(state.cursorRow, 3)
    XCTAssertEqual(state.cursorCol, 0)
    XCTAssertEqual(state.searchMatchIndex, 3)
  }

  // MARK: - yankText

  func test_yankText_visualLine_returnsFullLines() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 24, cols: 11)
    fake.rows = ["hello world", "foo bar", "baz"]
    var state = CopyModeState(rows: 24, cols: 11, cursorRow: 1, cursorCol: 0)
    state.subMode = .visualLine
    state.anchor = (row: 0, col: 0)

    XCTAssertEqual(controller.yankText(state, reader: fake), "hello world\nfoo bar")
  }

  func test_yankText_visualBlock_returnsColumnSlices() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 24, cols: 6)
    fake.rows = ["abcdef", "ghijkl"]
    var state = CopyModeState(rows: 24, cols: 6, cursorRow: 1, cursorCol: 3)
    state.subMode = .visualBlock
    state.anchor = (row: 0, col: 1)

    // Columns 1...3 of each row: "bcd" / "hij".
    XCTAssertEqual(controller.yankText(state, reader: fake), "bcd\nhij")
  }

  func test_yankText_noSelection_returnsNil() {
    let fake = FakeTerminalContent()
    fake.grid = (rows: 24, cols: 40)
    let state = CopyModeState(rows: 24, cols: 40, cursorRow: 0, cursorCol: 0)
    XCTAssertNil(controller.yankText(state, reader: fake))
  }
}
