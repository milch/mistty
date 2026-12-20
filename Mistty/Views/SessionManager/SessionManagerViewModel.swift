import AppKit
import Foundation

struct ItemMatchResult {
  let score: Double
  let displayNameIndices: [Int]
  let subtitleIndices: [Int]
}

@MainActor
enum SessionManagerItem {
  case attention(AttentionRow)
  case runningSession(MisttySession)
  case directory(URL)
  case sshHost(SSHHost)
  case newSession(query: String, directory: URL, createDirectory: Bool, sshCommand: String?)

  var id: String {
    switch self {
    case .attention(let row): return "attention-\(row.id)"
    case .runningSession(let s): return "session-\(s.id)"
    case .directory(let u): return "dir-\(u.path)"
    case .sshHost(let h): return "ssh-\(h.alias)"
    case .newSession: return "new-session"
    }
  }

  var displayName: String {
    switch self {
    case .attention(let row): return row.title
    case .runningSession(let s): return s.sidebarLabel
    case .directory(let u): return u.lastPathComponent
    case .sshHost(let h): return h.alias
    case .newSession(let query, let directory, let createDir, let sshCommand):
      if sshCommand != nil {
        let hostname = query.drop(while: { $0 != " " }).dropFirst().trimmingCharacters(
          in: .whitespaces)
        return "New SSH session: \(hostname)"
      } else if createDir {
        return "New session + create directory: \(directory.path)"
      } else {
        let name =
          query.contains("/") || query.hasPrefix("~")
          ? directory.lastPathComponent : query
        return "New session: \(name)"
      }
    }
  }

  var subtitle: String? {
    switch self {
    case .attention(let row):
      return [row.session, row.agent, row.summary].compactMap { $0 }.joined(separator: " · ")
    case .runningSession(let s): return s.directory.path
    case .directory(let u): return u.path
    case .sshHost(let h): return h.hostname
    case .newSession(_, let directory, _, let sshCommand):
      if sshCommand != nil {
        return sshCommand
      }
      return "\(directory.path) (\u{2318} for ~)"
    }
  }

  var frecencyKey: String? {
    switch self {
    case .runningSession(let s): return "session:\(s.name)"
    case .directory(let u): return "dir:\(u.path)"
    case .sshHost(let h): return "ssh:\(h.alias)"
    case .attention, .newSession: return nil
    }
  }

  var symbolName: String {
    switch self {
    case .attention(let row):
      switch row.reason {
      case .waiting: return "pause.circle"
      case .completed: return "checkmark.circle"
      case .notification: return "bell"
      }
    case .runningSession: return "terminal.fill"
    case .directory: return "folder"
    case .sshHost: return "network"
    case .newSession: return "plus.circle"
    }
  }

  var isAttention: Bool {
    if case .attention = self { return true }
    return false
  }

  var isRunningSession: Bool {
    if case .runningSession = self { return true }
    return false
  }

  var lastActivatedAt: Date? {
    if case .runningSession(let s) = self { return s.lastActivatedAt }
    return nil
  }
}

@Observable
@MainActor
final class SessionManagerViewModel {
  /// Multiplier applied to subtitle (path/hostname) match scores so a clean
  /// hit on the displayName outranks a scattered hit across a long subtitle.
  static let subtitlePenalty: Double = 0.6

  /// Multiplier applied to running-session match scores so an open session
  /// outranks a comparable directory or SSH host match.
  static let runningSessionBoost: Double = 1.5

  /// Multiplier applied to SSH-host matches when the query starts with "ssh ".
  static let sshQueryBoost: Double = 1.5

  var query = ""
  private var allItems: [SessionManagerItem] = []
  private var attentionTargets: [(item: SessionManagerItem, prepared: PreparedTargets)] = []
  /// Parallel to `allItems`: prepared targets for the fuzzy matcher. Built
  /// once when items load and reused across every keystroke — without
  /// this, each filter pass re-walked every item's display+subtitle
  /// strings to lowercase + byte-arrayify + histogram them. That cost
  /// grows with both `N items` and `keystrokes`, so it shows up most
  /// painfully on long typed queries.
  private var allPreparedTargets: [PreparedTargets] = []

  private struct PreparedTargets {
    let display: FuzzyMatcher.PreparedTarget?
    let subtitle: FuzzyMatcher.PreparedTarget?
    let prefixLen: Int
  }

  var filteredItems: [SessionManagerItem] = []
  var selectedIndex = 0
  private var movedSelection = false
  private(set) var didConfirmSelection = false
  private(set) var didConfirmAttentionSelection = false
  var matchResults: [String: ItemMatchResult] = [:]

  let state: WindowState
  let windowsStore: WindowsStore
  let attentionOnly: Bool
  private let frecencyService: FrecencyService
  private let recentDirectoriesProvider: @MainActor () async -> [URL]
  private let sshHostsProvider: @MainActor () -> [SSHHost]

  init(
    state: WindowState,
    windowsStore: WindowsStore,
    attentionOnly: Bool = false,
    frecencyService: FrecencyService = FrecencyService(),
    recentDirectories: @MainActor @escaping () async -> [URL] = ZoxideService.recentDirectories,
    sshHosts: @MainActor @escaping () -> [SSHHost] = SSHConfigService.loadHosts
  ) {
    self.attentionOnly = attentionOnly
    self.state = state
    self.windowsStore = windowsStore
    self.frecencyService = frecencyService
    self.recentDirectoriesProvider = recentDirectories
    self.sshHostsProvider = sshHosts
  }

  func load() async {
    guard !attentionOnly else { return }
    let dirs = await recentDirectoriesProvider()
    let sshHosts = sshHostsProvider()

    let activeDirectories = Set(state.sessions.map { $0.directory.standardizedFileURL })

    var items: [SessionManagerItem] = []
    items += state.sessions
      .filter { $0.id != state.activeSession?.id }
      .map { .runningSession($0) }
    items +=
      dirs
      .filter { !activeDirectories.contains($0.standardizedFileURL) }
      .map { .directory($0) }
    items += sshHosts.map { .sshHost($0) }

    allItems = items.sorted { a, b in
      // Running sessions always come first, ordered by most recently activated.
      if a.isRunningSession != b.isRunningSession { return a.isRunningSession }
      if a.isRunningSession {
        let aDate = a.lastActivatedAt ?? .distantPast
        let bDate = b.lastActivatedAt ?? .distantPast
        if aDate != bDate { return aDate > bDate }
      }
      let scoreA = a.frecencyKey.map { frecencyService.score(for: $0) } ?? 0
      let scoreB = b.frecencyKey.map { frecencyService.score(for: $0) } ?? 0
      if scoreA != scoreB { return scoreA > scoreB }
      return categoryOrder(a) < categoryOrder(b)
    }
    // Precompute prepared targets — the per-item lowercase/byte/histogram
    // work that previously ran on every keystroke now happens once.
    allPreparedTargets = allItems.map(prepareTargets)
    if movedSelection {
      applyFilterPreservingSelection()
    } else {
      applyFilter()
    }
  }

  func refreshAttention(_ rows: [AttentionRow]) {
    attentionTargets = rows.map { row in
      let item = SessionManagerItem.attention(row)
      return (item, prepareTargets(item))
    }
    applyFilterPreservingSelection()
  }

  private func applyFilterPreservingSelection() {
    let previousIndex = selectedIndex
    let selectedID = filteredItems.indices.contains(previousIndex)
      ? filteredItems[previousIndex].id : nil
    applyFilter()
    if let selectedID {
      selectedIndex = filteredItems.firstIndex { $0.id == selectedID }
        ?? min(previousIndex, max(0, filteredItems.count - 1))
    }
  }

  private func prepareTargets(_ item: SessionManagerItem) -> PreparedTargets {
    let fields = matchableFields(for: item)
    return PreparedTargets(
      display: FuzzyMatcher.prepare(target: fields.rawName),
      subtitle: fields.subtitle.flatMap { FuzzyMatcher.prepare(target: $0) },
      prefixLen: fields.prefixLen
    )
  }

  func updateQuery(_ newQuery: String) {
    query = newQuery
    movedSelection = false
    applyFilter()
  }

  /// Returns (rawName, subtitle, displayNamePrefixLength) for fuzzy matching.
  private func matchableFields(for item: SessionManagerItem) -> (
    rawName: String, subtitle: String?, prefixLen: Int
  ) {
    switch item {
    case .runningSession(let s):
      return (s.sidebarLabel, s.directory.path, 0)
    case .directory(let u):
      return (u.lastPathComponent, u.path, 0)
    case .sshHost(let h):
      return (h.alias, h.hostname, 0)
    case .attention:
      return (item.displayName, item.subtitle, 0)
    case .newSession:
      return ("", nil, 0)
    }
  }

  private func applyFilter() {
    matchResults = [:]

    let tokens = query.split(whereSeparator: \.isWhitespace)
    let waitingOnly = tokens.first?.lowercased() == "is:waiting"
    if tokens.isEmpty {
      filteredItems = attentionTargets.map(\.item) + allItems
      selectedIndex = allItems.isEmpty ? 0 : attentionTargets.count
      return
    }

    let searchTokens = waitingOnly ? tokens.dropFirst() : tokens[...]
    let isSSHQuery = tokens.first?.lowercased() == "ssh"

    // Prepare once per token — without this, every (item, field) call would
    // re-lowercase + re-arrayify the same token strings (4k+ wasted ops on
    // a 1k-item filter pass).
    let preparedTokens = searchTokens.compactMap { FuzzyMatcher.prepare(query: String($0)) }

    struct ScoredItem {
      let item: SessionManagerItem
      let result: ItemMatchResult
    }

    var attention: [SessionManagerItem] = []
    var scored: [ScoredItem] = []
    let ordinaryCount = waitingOnly ? 0 : allItems.count

    for index in 0..<(attentionTargets.count + ordinaryCount) {
      let item: SessionManagerItem
      let prepared: PreparedTargets
      if index < attentionTargets.count {
        (item, prepared) = attentionTargets[index]
        if waitingOnly, case .attention(let row) = item, row.reason != .waiting { continue }
      } else {
        let ordinaryIndex = index - attentionTargets.count
        item = allItems[ordinaryIndex]
        prepared = allPreparedTargets[ordinaryIndex]
      }
      let prepDisplay = prepared.display
      let prepSubtitle = prepared.subtitle
      let prefixLen = prepared.prefixLen

      var allTokensMatch = true
      var minScore = Double.infinity
      var displayIndices: [Int] = []
      var subtitleIndices: [Int] = []

      for token in preparedTokens {
        let displayMatch = prepDisplay.flatMap { FuzzyMatcher.match(query: token, target: $0) }
        let subtitleMatch = prepSubtitle.flatMap { FuzzyMatcher.match(query: token, target: $0) }

        // Subtitle matches are penalized so a clean displayName hit beats a
        // scattered match across a long path. Without this, a query like
        // "mist" can pick up boundary bonuses in
        // "/Users/manu/Developer/ha-is-there-..." and outscore "mistty".
        let subtitleScore = subtitleMatch.map { $0.score * Self.subtitlePenalty }

        if let dm = displayMatch, let sm = subtitleMatch, let ss = subtitleScore {
          if dm.score >= ss {
            minScore = min(minScore, dm.score)
            displayIndices.append(contentsOf: dm.matchedIndices.map { $0 + prefixLen })
          } else {
            minScore = min(minScore, ss)
            subtitleIndices.append(contentsOf: sm.matchedIndices)
          }
        } else if let dm = displayMatch {
          minScore = min(minScore, dm.score)
          displayIndices.append(contentsOf: dm.matchedIndices.map { $0 + prefixLen })
        } else if let sm = subtitleMatch, let ss = subtitleScore {
          minScore = min(minScore, ss)
          subtitleIndices.append(contentsOf: sm.matchedIndices)
        } else {
          allTokensMatch = false
          break
        }
      }

      guard allTokensMatch else { continue }

      var finalScore = minScore

      // Running session boost — prefer existing sessions over directories/SSH hosts
      // when match quality is comparable.
      if case .runningSession = item {
        finalScore = min(finalScore * Self.runningSessionBoost, 1.0)
      }

      // SSH boost
      if isSSHQuery, case .sshHost = item {
        finalScore = min(finalScore * Self.sshQueryBoost, 1.0)
      }

      let result = ItemMatchResult(
        score: finalScore,
        displayNameIndices: displayIndices,
        subtitleIndices: subtitleIndices
      )
      if item.isAttention {
        attention.append(item)
        matchResults[item.id] = result
      } else {
        scored.append(ScoredItem(item: item, result: result))
      }
    }

    if waitingOnly || attentionOnly {
      filteredItems = attention
      selectedIndex = 0
      return
    }

    // Sort by score desc, frecency as tiebreaker
    scored.sort { a, b in
      if a.result.score != b.result.score { return a.result.score > b.result.score }
      let freqA = a.item.frecencyKey.map { frecencyService.score(for: $0) } ?? 0
      let freqB = b.item.frecencyKey.map { frecencyService.score(for: $0) } ?? 0
      return freqA > freqB
    }

    filteredItems = attention + scored.map(\.item)
    for s in scored {
      matchResults[s.item.id] = s.result
    }

    if let newItem = resolveNewOption(query: query) {
      filteredItems.insert(newItem, at: attention.count)
      selectedIndex = scored.isEmpty ? 0 : attention.count + 1
    } else {
      selectedIndex = scored.isEmpty ? 0 : attention.count
    }
  }

  func moveUp() { moveSelection(to: max(0, selectedIndex - 1)) }

  func moveDown() {
    moveSelection(to: min(max(0, filteredItems.count - 1), selectedIndex + 1))
  }

  private func moveSelection(to index: Int) {
    guard index != selectedIndex else { return }
    movedSelection = true
    selectedIndex = index
  }

  func completionValue() -> String? {
    guard filteredItems.indices.contains(selectedIndex) else { return nil }
    let item = filteredItems[selectedIndex]
    switch item {
    case .attention, .newSession: return nil
    case .runningSession(let s): return s.sidebarLabel
    case .directory(let u): return u.path
    case .sshHost(let h): return h.alias
    }
  }

  private func categoryOrder(_ item: SessionManagerItem) -> Int {
    switch item {
    case .runningSession: return 0
    case .directory: return 1
    case .sshHost: return 2
    case .attention, .newSession: return -1
    }
  }

  private func resolveNewOption(query: String) -> SessionManagerItem? {
    let tokens = query.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return nil }

    let fm = FileManager.default

    // SSH-like: starts with "ssh "
    if tokens.first?.lowercased() == "ssh" {
      let hostname = query.drop(while: { $0 != " " }).dropFirst()
        .trimmingCharacters(in: .whitespaces)
      guard !hostname.isEmpty else { return nil }

      let config = MisttyConfig.load()
      let command = config.ssh.resolveCommand(for: hostname)
      let fullCommand = "\(command) \(hostname)"
      return .newSession(
        query: query,
        directory: fm.homeDirectoryForCurrentUser,
        createDirectory: false,
        sshCommand: fullCommand
      )
    }

    // Path-like: contains "/" or starts with "~"
    if query.contains("/") || query.hasPrefix("~") {
      let expanded = (query as NSString).expandingTildeInPath
      let url = URL(fileURLWithPath: expanded).standardized

      var isDir: ObjCBool = false
      if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
        if !isDir.boolValue { return nil }  // points to a file
        return .newSession(query: query, directory: url, createDirectory: false, sshCommand: nil)
      }

      // Check parent exists
      let parent = url.deletingLastPathComponent()
      var parentIsDir: ObjCBool = false
      if fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir), parentIsDir.boolValue {
        return .newSession(query: query, directory: url, createDirectory: true, sshCommand: nil)
      }

      return nil  // parent doesn't exist
    }

    // Plain text: create session with query as name in active pane's CWD
    let directory =
      state.activeSession?.activeTab?.activePane?.directory
      ?? state.activeSession?.directory
      ?? fm.homeDirectoryForCurrentUser
    return .newSession(query: query, directory: directory, createDirectory: false, sshCommand: nil)
  }

  func confirmAttention(paneID: Int, dismiss: () -> Void) {
    guard let target = windowsStore.pane(byId: paneID),
      windowsStore.trackedNSWindow(byId: target.window.id)?.window != nil,
      windowsStore.attentionRows.contains(where: { $0.id == paneID })
    else {
      dismiss()
      return
    }
    didConfirmSelection = true
    didConfirmAttentionSelection = true
    dismiss()
    windowsStore.focusAttention(paneID: paneID)
  }

  func confirmSelection(
    itemID: String? = nil, modifierFlags: NSEvent.ModifierFlags = [], dismiss: () -> Void = {}
  ) {
    let index = itemID.flatMap { id in filteredItems.firstIndex { $0.id == id } }
    guard let index = itemID == nil ? selectedIndex : index,
      filteredItems.indices.contains(index)
    else { return }
    let item = filteredItems[index]
    didConfirmSelection = !item.isAttention

    if let key = item.frecencyKey {
      frecencyService.recordAccess(for: key)
    }

    switch item {
    case .attention(let row):
      confirmAttention(paneID: row.id, dismiss: dismiss)
      return

    case .runningSession(let session):
      state.activeSession = session

    case .directory(let url):
      state.createSession(name: url.lastPathComponent, directory: url)

    case .sshHost(let host):
      let config = MisttyConfig.load()
      let command = config.ssh.resolveCommand(for: host.alias)
      let fullCommand = "\(command) \(host.alias)"
      let session = state.createSession(
        name: host.alias,
        directory: FileManager.default.homeDirectoryForCurrentUser,
        exec: fullCommand
      )
      session.sshCommand = fullCommand

    case .newSession(let query, var directory, let createDir, let sshCommand):
      let fm = FileManager.default

      // Cmd modifier overrides to home
      if modifierFlags.contains(.command) {
        directory = fm.homeDirectoryForCurrentUser
      }

      if let sshCommand {
        let hostname = query.drop(while: { $0 != " " }).dropFirst()
          .trimmingCharacters(in: .whitespaces)
        let session = state.createSession(
          name: hostname,
          directory: fm.homeDirectoryForCurrentUser,
          exec: sshCommand
        )
        session.sshCommand = sshCommand
      } else {
        // Create directory if needed (use withIntermediateDirectories: true
        // to handle race condition where directory was created between filter and confirm)
        if createDir {
          try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let isPathLike = query.contains("/") || query.hasPrefix("~")
        let name = isPathLike ? directory.lastPathComponent : query
        // When the user typed a plain-text name (not a path, not SSH),
        // record it as customName so the sidebar shows it verbatim even if
        // the active pane's CWD changes later.
        let customName: String? = isPathLike ? nil : query
        state.createSession(name: name, directory: directory, customName: customName)
      }

      // Record frecency for the new session
      let sessionName =
        sshCommand != nil
        ? query.drop(while: { $0 != " " }).dropFirst().trimmingCharacters(in: .whitespaces)
        : (query.contains("/") || query.hasPrefix("~") ? directory.lastPathComponent : query)
      frecencyService.recordAccess(for: "session:\(sessionName)")
    }
    dismiss()
  }
}
