import AppKit

struct CopyModeState {
  let rows: Int
  let cols: Int
  var cursorRow: Int
  var cursorCol: Int = 0

  // Sub-mode
  var subMode: CopySubMode = .normal
  var anchor: (row: Int, col: Int)? {
    didSet {
      if anchor == nil { agentSelection = nil }
    }
  }
  var agentSelection: AgentSelection?
  var selectionRows: Range<Int> { agentSelection?.viewport ?? 0..<rows }

  // Search
  var searchQuery: String = ""

  // Pending input
  var pendingCount: Int?
  var pendingFindChar: FindCharKind?
  var lastFind: (kind: FindCharKind, char: Character)?
  var pendingG: Bool = false
  var showingHelp: Bool = false
  /// `gh` toggles the small mode-indicator toast at the bottom of the
  /// viewport. Independent of the help overlay (`g?`).
  var toastHidden: Bool = false

  /// Vim "desired column" — remembered during vertical movement (j/k).
  /// Set to Int.max by $ to mean "end of line". Reset by horizontal motions.
  var desiredCol: Int?

  // Phase 2: Scrollback & search
  var searchDirection: SearchDirection = .forward
  var searchMatchIndex: Int?
  var searchMatchTotal: Int?
  var pendingContinuation: ContinuationState?
  /// Incremented on every scroll. Forces SwiftUI re-render of CopyModeOverlay
  /// because the struct value changes, even when cursorRow/cursorCol don't
  /// (e.g., j at bottom row scrolls viewport but cursor stays at row 23).
  var scrollGeneration: Int = 0
  struct PendingRedraw {
    let id = UUID()
    let before: String?
    var retryRows: Int?
    var remainingJumpPages = 0
    var selectionFrame: [String]?
    var remainingRows = 0
    var keys: [(key: Character, code: UInt16, modifiers: NSEvent.ModifierFlags)] = []
  }
  var pendingRedraw: PendingRedraw?
  var lastAgentScroll = 0
  /// Cached search-match positions in SCREEN coordinates, sorted by
  /// (row, col). Rebuilt by ContentView's `runSearch` when the query or
  /// the scrollback row count changes — n/N presses reuse the cache
  /// instead of re-reading the entire scrollback over FFI twice per
  /// keypress. `searchMatchesQuery`/`searchMatchesTotalRows` are the
  /// cache key.
  var searchMatches: [SearchMatch] = []
  var searchMatchesQuery: String?
  var searchMatchesTotalRows: Int = 0
  var hint: HintState?

  init(rows: Int, cols: Int, cursorRow: Int? = nil, cursorCol: Int? = nil) {
    self.rows = rows
    self.cols = cols
    self.cursorRow = min(max(cursorRow ?? (rows - 1), 0), rows - 1)
    self.cursorCol = min(max(cursorCol ?? 0, 0), cols - 1)
  }

  // MARK: - Backward compatibility (used by overlay)

  var isSelecting: Bool { subMode == .visual || subMode == .visualLine || subMode == .visualBlock }
  var isSearching: Bool { subMode == .searchForward || subMode == .searchReverse }
  var isHinting: Bool { subMode == .hint }

  var selectionRange: (start: (row: Int, col: Int), end: (row: Int, col: Int))? {
    guard isSelecting, let anchor = anchor else { return nil }
    return (anchor, (cursorRow, cursorCol))
  }

  // MARK: - Private movement helpers

  /// Move vertically by delta rows. Returns scroll overflow (0 = no scroll needed).
  private mutating func moveVertical(delta: Int, desiredColumn: Int) -> Int {
    desiredCol = desiredColumn
    cursorCol = clampCol(desiredColumn)
    let targetRow = cursorRow + delta
    cursorRow = min(max(targetRow, selectionRows.lowerBound), selectionRows.upperBound - 1)
    return targetRow - cursorRow
  }

  private mutating func moveLeft() { cursorCol = max(0, cursorCol - 1) }
  private mutating func moveRight() { cursorCol = min(cols - 1, cursorCol + 1) }
  private mutating func moveToLineStart() { cursorCol = 0 }
  private mutating func moveToLineEnd() { cursorCol = cols - 1 }
  private mutating func moveToTop() {
    cursorRow = 0
    cursorCol = 0
  }
  private mutating func moveToBottom() {
    cursorRow = rows - 1
    cursorCol = 0
  }

  // MARK: - Key handling

  mutating func handleKey(
    key: Character,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    lineReader: (Int) -> String?
  ) -> [CopyModeAction] {

    // Help overlay: any key dismisses it (consumed)
    if showingHelp {
      showingHelp = false
      return [.hideHelp]
    }

    // Hint submode
    if subMode == .hint {
      if keyCode == 53 { return handleEscape() }  // Escape works
      if modifiers.contains(.control) {
        // Let paging (Ctrl-d/u/f/b) fall through to normal handling so the
        // viewport scrolls and the hint overlay re-scans.
        return handleNormalKey(key: key, keyCode: keyCode, modifiers: modifiers, lineReader: lineReader)
      }
      return handleHintKey(key: key, modifiers: modifiers)
    }

    // Escape
    if keyCode == 53 {
      return handleEscape()
    }

    // Search mode (has its own Return handling to confirm the query)
    if isSearching {
      return handleSearchKey(key: key, keyCode: keyCode)
    }

    // Return: exit copy mode directly. Yank happens in the action handler
    // when a selection is active, matching the `y` shortcut's semantics.
    if keyCode == 36 {
      return [.exitCopyMode]
    }

    // Pending find char: next key is the target character
    if pendingFindChar != nil {
      let actions = handleFindCharTarget(key, lineReader: lineReader)
      clampCursorToLineContent(lineReader: lineReader)
      return actions
    }

    // Pending g: resolve two-key sequence
    if pendingG {
      let actions = handlePendingG(
        key: key, keyCode: keyCode, modifiers: modifiers, lineReader: lineReader)
      clampCursorToLineContent(lineReader: lineReader)
      return actions
    }

    // Digit accumulation
    if let digit = key.wholeNumberValue {
      if digit != 0 || pendingCount != nil {
        pendingCount = Int(Int16(clamping: (pendingCount ?? 0) * 10 + digit))
        return []
      }
      // digit == 0 with no pending count -> line start (fall through)
    }

    let actions = handleNormalKey(
      key: key, keyCode: keyCode, modifiers: modifiers, lineReader: lineReader)
    clampCursorToLineContent(lineReader: lineReader)
    return actions
  }

  // MARK: - Escape

  private mutating func handleEscape() -> [CopyModeAction] {
    switch subMode {
    case .visual, .visualLine, .visualBlock:
      subMode = .normal
      anchor = nil
      pendingContinuation = nil
      return [.enterSubMode(.normal)]
    case .searchForward, .searchReverse:
      subMode = .normal
      searchQuery = ""
      pendingContinuation = nil
      return [.cancelSearch, .enterSubMode(.normal)]
    case .normal:
      pendingContinuation = nil
      return [.exitCopyMode]
    case .hint:
      let direct = hint?.enteredDirectly ?? false
      subMode = .normal
      hint = nil
      pendingContinuation = nil
      if direct {
        return [.exitHintMode, .exitCopyMode]
      }
      return [.exitHintMode, .enterSubMode(.normal)]
    }
  }

  // MARK: - Search keys

  private mutating func handleSearchKey(key: Character, keyCode: UInt16) -> [CopyModeAction] {
    if keyCode == 36 {  // Return
      subMode = .normal
      return [.confirmSearch]
    }
    if keyCode == 51 {  // Backspace
      _ = searchQuery.popLast()
      return [.updateSearch(query: searchQuery)]
    }
    searchQuery.append(key)
    return [.updateSearch(query: searchQuery)]
  }

  // MARK: - Normal key dispatch

  private mutating func handleNormalKey(
    key: Character,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    lineReader: (Int) -> String?
  ) -> [CopyModeAction] {
    let hadExplicitCount = pendingCount != nil
    let count = pendingCount ?? 1
    pendingCount = nil

    // Most motions reset desiredCol; j/k/$ override below
    let savedDesiredCol = desiredCol
    desiredCol = nil

    // Ctrl-key paging commands
    if modifiers.contains(.control) {
      switch key {
      case "d":
        return pageScrollActions(delta: count * (rows / 2))
      case "u":
        return pageScrollActions(delta: -count * (rows / 2))
      case "f":
        return pageScrollActions(delta: count * rows)
      case "b":
        return pageScrollActions(delta: -count * rows)
      default:
        break
      }
    }

    switch key {
    // Navigation
    case "h": return repeatMotion(count) { $0.moveLeft() }
    case "j":
      let scrollDelta = moveVertical(delta: count, desiredColumn: savedDesiredCol ?? cursorCol)
      var result = motionActions()
      if scrollDelta != 0 {
        result.insert(.scroll(deltaRows: scrollDelta), at: 0)
      }
      return result
    case "k":
      let scrollDelta = moveVertical(delta: -count, desiredColumn: savedDesiredCol ?? cursorCol)
      var result = motionActions()
      if scrollDelta != 0 {
        result.insert(.scroll(deltaRows: scrollDelta), at: 0)
      }
      return result
    case "l": return repeatMotion(count) { $0.moveRight() }
    case "0":
      moveToLineStart()
      return motionActions()
    case "$":
      desiredCol = Int.max
      moveToLineEnd()
      return motionActions()
    case "G":
      if hadExplicitCount {
        cursorRow = min(max(count - 1, 0), rows - 1)
        cursorCol = 0
        return motionActions()
      } else {
        cursorRow = rows - 1
        cursorCol = 0
        return [.scrollToBottom] + motionActions()
      }
    case "g":
      pendingG = true
      return []

    // Vim viewport-relative motions: H/M/L stay within the visible viewport.
    case "H":
      cursorRow = min(max(count - 1, 0), rows - 1)
      cursorCol = 0
      return motionActions()
    case "M":
      cursorRow = max(0, rows / 2)
      cursorCol = 0
      return motionActions()
    case "L":
      cursorRow = max(0, rows - count)
      cursorCol = 0
      return motionActions()

    // Visual modes
    case "v":
      if modifiers.contains(.control) {
        return toggleVisualMode(.visualBlock)
      }
      return toggleVisualMode(.visual)
    case "V":
      return toggleVisualMode(.visualLine)

    // Search
    case "/":
      anchor = nil
      subMode = .searchForward
      searchDirection = .forward
      searchQuery = ""
      return [.startSearch]
    case "?":
      anchor = nil
      subMode = .searchReverse
      searchDirection = .reverse
      searchQuery = ""
      return [.startSearch]
    case "n":
      if !searchQuery.isEmpty { return [.searchNext] }
      return []
    case "N":
      if !searchQuery.isEmpty { return [.searchPrev] }
      return []

    // Find char (restore count so handleFindCharTarget can use it)
    case "f":
      pendingFindChar = .f
      pendingCount = hadExplicitCount ? count : nil
      return []
    case "F":
      pendingFindChar = .F
      pendingCount = hadExplicitCount ? count : nil
      return []
    case "t":
      pendingFindChar = .t
      pendingCount = hadExplicitCount ? count : nil
      return []
    case "T":
      pendingFindChar = .T
      pendingCount = hadExplicitCount ? count : nil
      return []
    case ";": return repeatFindChar(count: count, reverse: false, lineReader: lineReader)
    case ",": return repeatFindChar(count: count, reverse: true, lineReader: lineReader)

    // Word motions
    case "w":
      return wordMotion(count: count, pendingMotionType: .wordForward(bigWord: false), lineReader: lineReader) { line, col in
        WordMotion.nextWordStart(in: line, from: col, bigWord: false)
      }
    case "W":
      return wordMotion(count: count, pendingMotionType: .wordForward(bigWord: true), lineReader: lineReader) { line, col in
        WordMotion.nextWordStart(in: line, from: col, bigWord: true)
      }
    case "b":
      return wordMotionBackward(count: count, pendingMotionType: .wordBackward(bigWord: false), lineReader: lineReader) { line, col in
        WordMotion.prevWordStart(in: line, from: col, bigWord: false)
      }
    case "B":
      return wordMotionBackward(count: count, pendingMotionType: .wordBackward(bigWord: true), lineReader: lineReader) { line, col in
        WordMotion.prevWordStart(in: line, from: col, bigWord: true)
      }
    case "e":
      return wordMotion(count: count, pendingMotionType: .wordEndForward(bigWord: false), lineReader: lineReader) { line, col in
        WordMotion.nextWordEnd(in: line, from: col, bigWord: false)
      }
    case "E":
      return wordMotion(count: count, pendingMotionType: .wordEndForward(bigWord: true), lineReader: lineReader) { line, col in
        WordMotion.nextWordEnd(in: line, from: col, bigWord: true)
      }

    // Yank / hint entry
    case "y":
      if isSelecting { return [.exitCopyMode] }
      return [.enterHintMode(.copy, .patterns), .requestHintScan]
    case "o":
      return [.enterHintMode(.open, .patterns), .requestHintScan]
    case "Y":
      if isSelecting { return [] }
      return [.enterHintMode(.copy, .lines), .requestHintScan]
    // `c` jumps the cursor to a hinted label without copying or opening,
    // staying in copy mode so the user can start a visual selection from
    // the new position. Skipped while a selection is live so the key
    // doesn't blow away an in-progress visual.
    case "c":
      if isSelecting { return [] }
      return [.enterHintMode(.cursor, .patterns), .requestHintScan]

    default:
      return []
    }
  }

  // MARK: - Pending g resolution

  private mutating func handlePendingG(
    key: Character,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    lineReader: (Int) -> String?
  ) -> [CopyModeAction] {
    pendingG = false
    desiredCol = nil
    switch key {
    case "g":
      cursorRow = 0
      cursorCol = 0
      return [.scrollToTop] + motionActions()
    case "e":
      let count = pendingCount ?? 1
      pendingCount = nil
      return wordMotionBackward(count: count, pendingMotionType: .wordEndBackward(bigWord: false), lineReader: lineReader) { line, col in
        WordMotion.prevWordEnd(in: line, from: col, bigWord: false)
      }
    case "E":
      let count = pendingCount ?? 1
      pendingCount = nil
      return wordMotionBackward(count: count, pendingMotionType: .wordEndBackward(bigWord: true), lineReader: lineReader) { line, col in
        WordMotion.prevWordEnd(in: line, from: col, bigWord: true)
      }
    case "?":
      showingHelp.toggle()
      return showingHelp ? [.showHelp] : [.hideHelp]
    case "h":
      toastHidden.toggle()
      return []
    default:
      // Cancel g, process key normally
      return handleNormalKey(
        key: key, keyCode: keyCode, modifiers: modifiers, lineReader: lineReader)
    }
  }

  // MARK: - Visual mode toggling

  private mutating func toggleVisualMode(_ target: CopySubMode) -> [CopyModeAction] {
    if subMode == target {
      subMode = .normal
      anchor = nil
      return [.enterSubMode(.normal)]
    } else {
      if anchor == nil {
        anchor = (cursorRow, cursorCol)
      }
      subMode = target
      return [.enterSubMode(target), .updateSelection]
    }
  }

  // MARK: - Find char

  private mutating func handleFindCharTarget(_ char: Character, lineReader: (Int) -> String?)
    -> [CopyModeAction]
  {
    guard let kind = pendingFindChar else { return [] }
    pendingFindChar = nil
    desiredCol = nil
    lastFind = (kind: kind, char: char)

    let count = pendingCount ?? 1
    pendingCount = nil
    return executeFindChar(kind: kind, char: char, count: count, lineReader: lineReader)
  }

  private mutating func repeatFindChar(count: Int, reverse: Bool, lineReader: (Int) -> String?)
    -> [CopyModeAction]
  {
    guard let last = lastFind else { return [] }
    let kind = reverse ? last.kind.reversed : last.kind
    return executeFindChar(kind: kind, char: last.char, count: count, lineReader: lineReader)
  }

  private mutating func executeFindChar(
    kind: FindCharKind, char: Character, count: Int, lineReader: (Int) -> String?
  ) -> [CopyModeAction] {
    guard let line = lineReader(cursorRow) else { return [] }
    let chars = Array(line)

    var found = 0
    var targetCol: Int?

    if kind.isForward {
      let searchStart = min(cursorCol + 1, chars.count)
      for i in searchStart..<chars.count {
        if chars[i] == char {
          found += 1
          if found == count {
            targetCol = (kind == .t) ? i - 1 : i
            break
          }
        }
      }
    } else {
      let searchStart = min(cursorCol - 1, chars.count - 1)
      for i in stride(from: searchStart, through: 0, by: -1) {
        if chars[i] == char {
          found += 1
          if found == count {
            targetCol = (kind == .T) ? i + 1 : i
            break
          }
        }
      }
    }

    if let col = targetCol {
      cursorCol = col
      return motionActions()
    }
    return []
  }

  // MARK: - Movement helpers (private, used by handleKey)

  private func pageScrollActions(delta: Int) -> [CopyModeAction] {
    [.scroll(deltaRows: Int(Int16(clamping: delta))), .cursorMoved]
  }

  private mutating func repeatMotion(_ count: Int, _ motion: (inout CopyModeState) -> Void)
    -> [CopyModeAction]
  {
    for _ in 0..<count { motion(&self) }
    return motionActions()
  }

  /// Clamp cursorCol to the last non-whitespace character on the current line.
  mutating func clampCursorToLineContent(lineReader: (Int) -> String?) {
    guard let line = lineReader(cursorRow) else { return }
    let lastContent = WordMotion.lastNonWhitespaceIndex(in: line)
    if lastContent >= 0 {
      cursorCol = min(cursorCol, lastContent)
    } else {
      cursorCol = 0  // empty/whitespace-only line
    }
  }

  private func motionActions() -> [CopyModeAction] {
    if isSelecting {
      return [.cursorMoved, .updateSelection]
    }
    return [.cursorMoved]
  }

  // MARK: - Word motion helpers

  /// Execute a forward word motion with cross-line wrapping.
  private mutating func wordMotion(
    count: Int,
    pendingMotionType: PendingMotion,
    lineReader: (Int) -> String?,
    motion: (String, Int) -> Int?
  ) -> [CopyModeAction] {
    for i in 0..<count {
      guard let line = lineReader(cursorRow) else { break }
      if let newCol = motion(line, cursorCol) {
        cursorCol = newCol
      } else {
        // Need to wrap to next line
        if cursorRow < rows - 1 {
          cursorRow += 1
          cursorCol = 0
          // Skip leading whitespace on the new line
          if let nextLine = lineReader(cursorRow) {
            let chars = Array(nextLine)
            var j = 0
            while j < chars.count && chars[j].isWhitespace { j += 1 }
            if j < chars.count { cursorCol = j }
          }
        } else {
          // At viewport bottom — scroll and continue
          let remaining = count - i
          pendingContinuation = ContinuationState(
            motion: pendingMotionType, remaining: remaining)
          return [.scroll(deltaRows: 1), .needsContinuation]
        }
      }
    }
    return motionActions()
  }

  /// Execute a backward word motion with cross-line wrapping
  private mutating func wordMotionBackward(
    count: Int,
    pendingMotionType: PendingMotion,
    lineReader: (Int) -> String?,
    motion: (String, Int) -> Int?
  ) -> [CopyModeAction] {
    for i in 0..<count {
      guard let line = lineReader(cursorRow) else { break }
      if let newCol = motion(line, cursorCol) {
        cursorCol = newCol
      } else {
        if cursorRow > 0 {
          cursorRow -= 1
          if let prevLine = lineReader(cursorRow) {
            cursorCol = max(0, prevLine.count - 1)
          } else {
            cursorCol = 0
          }
        } else {
          // At viewport top — scroll and continue
          let remaining = count - i
          pendingContinuation = ContinuationState(
            motion: pendingMotionType, remaining: remaining)
          return [.scroll(deltaRows: -1), .needsContinuation]
        }
      }
    }
    return motionActions()
  }

  // MARK: - Hint mode

  mutating func applyHintEntry(
    action: HintAction,
    source: HintSource,
    uppercaseAction: HintAction = .open,
    alphabet: String = "asdfghjkl",
    enteredDirectly: Bool = false
  ) {
    subMode = .hint
    anchor = nil
    hint = HintState(
      action: action,
      source: source,
      matches: [],
      labels: [],
      uppercaseAction: uppercaseAction,
      alphabet: alphabet,
      enteredDirectly: enteredDirectly
    )
  }

  mutating func setHintMatches(_ matches: [HintMatch]) {
    guard subMode == .hint else { return }
    hint?.allMatches = matches
    applyHintFilter()
  }

  /// Rebuild `matches` + `labels` from `allMatches` using current `filter`.
  private mutating func applyHintFilter() {
    guard var h = hint else { return }
    let filtered: [HintMatch]
    if let f = h.filter {
      filtered = h.allMatches.filter { $0.kind == f }
    } else {
      filtered = h.allMatches
    }
    h.matches = filtered
    h.labels = HintLabels.generate(count: filtered.count, alphabet: h.alphabet)
    h.typedPrefix = ""
    hint = h
  }

  /// Switch the hint action without leaving hint mode. Bound to the
  /// digit keys (1 / 2 / 3) inside hint mode so the user can flip from
  /// the entry-key default without re-entering.
  mutating func setHintAction(_ action: HintAction) {
    guard var h = hint else { return }
    h.action = action
    hint = h
  }

  /// Cycle hint filter in priority order (highest first), skipping kinds with zero matches.
  mutating func cycleHintFilter() {
    guard var h = hint, h.source == .patterns else { return }
    let order: [HintKind?] = [
      nil, .url, .email, .uuid, .path, .hash, .ipv4, .ipv6, .envVar, .number, .quoted, .codeSpan,
    ]
    let startIdx = order.firstIndex(where: { $0 == h.filter }) ?? 0
    for step in 1...order.count {
      let candidate = order[(startIdx + step) % order.count]
      if candidate == nil || h.allMatches.contains(where: { $0.kind == candidate }) {
        h.filter = candidate
        hint = h
        applyHintFilter()
        return
      }
    }
  }

  private mutating func handleHintKey(
    key: Character,
    modifiers: NSEvent.ModifierFlags = []
  ) -> [CopyModeAction] {
    // Direct action selectors. A shift-based cycle would fight the toast's
    // shift-held preview ("HINT (open · all)" while shift is down), so the
    // user gets explicit number keys instead. Digits aren't part of the
    // default hint alphabet so they can't collide with labels. Require
    // an unmodified press so Shift+1 (which produces "!" on a US layout
    // via `charactersIgnoringModifiers`) doesn't accidentally swap.
    if modifiers.isEmpty {
      switch key {
      case "1":
        setHintAction(.copy)
        return [.cursorMoved]
      case "2":
        setHintAction(.open)
        return [.cursorMoved]
      case "3":
        setHintAction(.cursor)
        return [.cursorMoved]
      default:
        break
      }
    }

    // Tab cycles match-kind filter (patterns source only).
    if key == "\t" {
      guard hint?.source == .patterns else { return [] }
      cycleHintFilter()
      return [.cursorMoved]  // forces overlay re-render
    }

    guard var h = hint else { return [] }

    let lower = Character(key.lowercased())
    if !lower.isLetter { return exitHintCleanly() }

    if h.typedPrefix.isEmpty {
      if let idx = h.labels.firstIndex(where: { $0 == String(lower) }) {
        return executeHint(at: idx, typedUppercase: key.isUppercase)
      }
      let hasPrefix = h.labels.contains(where: { $0.count == 2 && $0.first == lower })
      if hasPrefix {
        h.typedPrefix = String(lower)
        hint = h
        return [.hintInput(key)]
      }
      return exitHintCleanly()
    } else {
      let target = h.typedPrefix + String(lower)
      if let idx = h.labels.firstIndex(where: { $0 == target }) {
        return executeHint(at: idx, typedUppercase: key.isUppercase)
      }
      return exitHintCleanly()
    }
  }

  private mutating func executeHint(at index: Int, typedUppercase: Bool) -> [CopyModeAction] {
    guard let h = hint, index < h.matches.count else { return exitHintCleanly() }
    let match = h.matches[index]

    // Action swap is driven by the *last* typed character's case.
    // For 2-char labels the second char carries the signal.
    // lowercase → h.action (default from entry key); uppercase → h.uppercaseAction (from config)
    let action: HintAction = typedUppercase ? h.uppercaseAction : h.action

    subMode = .normal
    hint = nil

    switch action {
    case .copy:
      return [.copyText(match.text), .exitHintMode, .exitCopyMode]
    case .open:
      return [.openItem(match.text), .exitHintMode, .exitCopyMode]
    case .cursor:
      cursorRow = clampRow(match.range.startRow)
      cursorCol = clampCol(match.range.startCol)
      desiredCol = cursorCol
      return [.cursorMoved, .exitHintMode]
    }
  }

  private func clampRow(_ row: Int) -> Int {
    min(max(row, 0), max(rows - 1, 0))
  }

  private func clampCol(_ col: Int) -> Int {
    min(max(col, 0), max(cols - 1, 0))
  }

  private mutating func exitHintCleanly() -> [CopyModeAction] {
    let direct = hint?.enteredDirectly ?? false
    subMode = .normal
    hint = nil
    if direct {
      return [.exitHintMode, .exitCopyMode]
    }
    return [.exitHintMode, .enterSubMode(.normal)]
  }

  // MARK: - Continuation

  mutating func continuePendingMotion(
    lineReader: (Int) -> String?
  ) -> [CopyModeAction] {
    guard let continuation = pendingContinuation else { return [] }
    pendingContinuation = nil

    // Position cursor appropriately for the continued motion
    switch continuation.motion {
    case .wordForward, .wordEndForward:
      cursorCol = 0
      // Skip to first non-whitespace
      if let line = lineReader(cursorRow) {
        let chars = Array(line)
        var i = 0
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        if i < chars.count { cursorCol = i }
      }
    case .wordBackward, .wordEndBackward:
      if let line = lineReader(cursorRow) {
        cursorCol = max(0, line.count - 1)
      } else {
        cursorCol = 0
      }
    }

    // If remaining count > 1, continue the motion
    if continuation.remaining > 1 {
      let motionFn: (String, Int) -> Int?
      let isForward: Bool

      switch continuation.motion {
      case .wordForward(let bigWord):
        motionFn = { line, col in WordMotion.nextWordStart(in: line, from: col, bigWord: bigWord) }
        isForward = true
      case .wordBackward(let bigWord):
        motionFn = { line, col in WordMotion.prevWordStart(in: line, from: col, bigWord: bigWord) }
        isForward = false
      case .wordEndForward(let bigWord):
        motionFn = { line, col in WordMotion.nextWordEnd(in: line, from: col, bigWord: bigWord) }
        isForward = true
      case .wordEndBackward(let bigWord):
        motionFn = { line, col in WordMotion.prevWordEnd(in: line, from: col, bigWord: bigWord) }
        isForward = false
      }

      if isForward {
        return wordMotion(count: continuation.remaining - 1, pendingMotionType: continuation.motion, lineReader: lineReader, motion: motionFn)
      } else {
        return wordMotionBackward(count: continuation.remaining - 1, pendingMotionType: continuation.motion, lineReader: lineReader, motion: motionFn)
      }
    }

    clampCursorToLineContent(lineReader: lineReader)
    return motionActions()
  }
}

enum CopyModeYank {
  /// Lexicographic min/max on `(row, col)` so callers can pass `top_left`
  /// and `bottom_right` to `ghostty_surface_read_text` in the order ghostty
  /// requires.
  static func normalize(
    anchor: (row: Int, col: Int),
    cursor: (row: Int, col: Int)
  ) -> (top: (row: Int, col: Int), bottom: (row: Int, col: Int)) {
    let aFirst = anchor.row < cursor.row
      || (anchor.row == cursor.row && anchor.col <= cursor.col)
    if aFirst { return (top: anchor, bottom: cursor) }
    return (top: cursor, bottom: anchor)
  }
}
