import AppKit
import MisttyShared
import SwiftUI
import UniformTypeIdentifiers

/// Prefix on the dragged tab payload. Carried as a plain UTF-8 NSString
/// so the drop side can use the well-trodden NSItemProvider(object:)
/// path. A custom UTI would have been cleaner but macOS rewrites
/// dynamic UTIs through the pasteboard layer and the filter stopped
/// matching on the drop side; .draggable/.dropDestination had the
/// same problem one layer up. Drops missing this prefix are ignored
/// so arbitrary text dragged into the sidebar can't trigger a reorder.
private let sidebarTabDragPrefix = "mistty-sidebar-tab:"

/// Session-level shared state for the in-progress drag. Hoisting this
/// out of per-row `@State` makes the cleanup reliable: after
/// `performDrop` sets `hoveredTabID = nil`, any trailing `dropUpdated`
/// tick on the same row can be filtered out ("only mutate if we're
/// already the hovered row"). With per-row state, that trailing tick
/// would un-clear the indicator.
@MainActor
@Observable
final class SidebarTabDropTracker {
  var hoveredTabID: Int? = nil
  var position: SidebarTabRow.DropHover = .above
}

/// Session id of whichever tab is currently being dragged. `.onDrag`
/// stamps this; drop delegates read it synchronously to decide whether
/// the drag is from their own session. Cross-session moves aren't
/// supported yet, and the drop callbacks don't have access to the
/// payload synchronously (NSItemProvider loads are async), so this is
/// the only way to suppress the misleading insertion indicator before
/// the drop actually fires. Stale value between drags is harmless —
/// no drag is in progress to read it.
@MainActor private var sidebarDragSourceSessionID: Int? = nil

private enum SidebarRowID: Hashable {
  case attention(Int)
  case session(Int)
  case tab(Int)
}

private extension AttentionRow {
  var sidebarID: SidebarRowID { .attention(id) }
}

private extension MisttySession {
  var sidebarID: SidebarRowID { .session(id) }
}

private extension MisttyTab {
  var sidebarID: SidebarRowID { .tab(id) }
}

struct SidebarView: View {
  @Bindable var state: WindowState
  var windowsStore: WindowsStore
  @Binding var width: CGFloat
  var titleBarStyle: TitleBarStyle = .hiddenWithLights
  /// When true, the tab bar is currently visible and owns the
  /// `.misttyRenameTab` menu/shortcut editor. The sidebar then skips
  /// that notification to avoid two simultaneous inline editors.
  var tabBarVisible: Bool = false

  var body: some View {
    let attention = windowsStore.attentionRows
    List {
      if !attention.isEmpty {
        sidebarHeader("ATTENTION", count: attention.count)
          .accessibilityLabel("Attention, \(attention.count) items")
        ForEach(attention, id: \.sidebarID) { row in
          SidebarAttentionRow(row: row, windowID: state.id, windowsStore: windowsStore)
        }
      }
      sidebarHeader("SESSIONS")
      ForEach(state.sessions, id: \.sidebarID) { session in
        SessionRowView(session: session, state: state, tabBarVisible: tabBarVisible)
      }
      .onMove { source, destination in
        state.moveSessions(from: source, to: destination)
      }
    }
    .listStyle(.sidebar)
    .padding(.top, titleBarStyle.hasTrafficLights ? 28 : 0)
    .frame(width: width)
    .overlay(alignment: .trailing) {
      SidebarDragHandle(width: $width)
    }
  }

  private func sidebarHeader(_ title: LocalizedStringKey, count: Int? = nil) -> some View {
    HStack(spacing: 6) {
      Text(title)
        .font(.callout.weight(.semibold))
      if let count {
        Text(count.formatted())
          .monospacedDigit()
          .padding(.horizontal, 5)
          .frame(minWidth: 16, minHeight: 16)
          .background(.primary.opacity(0.10), in: Capsule())
      }
    }
    .font(.caption.weight(.semibold))
    .fixedSize(horizontal: true, vertical: false)
    .foregroundStyle(.secondary)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isHeader)
  }
}

private extension Color {
  static func completionTint(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.28, green: 0.77, blue: 0.46) : Color(red: 0.13, green: 0.63, blue: 0.34)
  }
}

private struct SidebarAttentionRow: View {
  @Environment(\.colorScheme) private var colorScheme
  let row: AttentionRow
  let windowID: Int
  let windowsStore: WindowsStore

  var body: some View {
    let dark = colorScheme == .dark
    let indicator: AgentStatusIndicator
    let tint: Color
    switch row.reason {
    case .waiting:
      indicator = AgentStatusIndicator(.needsInput)
      tint = dark ? Color(red: 0.92, green: 0.60, blue: 0.22) : Color(red: 0.88, green: 0.51, blue: 0.09)
    case .completed:
      indicator = AgentStatusIndicator(.done)
      tint = .completionTint(colorScheme)
    case .notification:
      indicator = .notification
      tint = dark ? Color(red: 0.65, green: 0.66, blue: 0.71) : Color(red: 0.51, green: 0.52, blue: 0.56)
    }
    let isRemote = row.windowID != windowID
    let context = "\(row.title), \(indicator.label), session \(row.session), window \(row.windowID)"
    let label = row.unread ? context + ", unread" : context
    return Button {
      windowsStore.focusAttention(paneID: row.id)
    } label: {
      HStack(spacing: 6) {
        Text(row.title)
          .lineLimit(1)
        Spacer(minLength: 0)
        if isRemote {
          Text("↗")
            .foregroundStyle(.secondary)
        }
        indicator.padding(.trailing, 4)
      }
      .padding(.leading, 8)
      .frame(minHeight: 25)
      .background(tint.opacity(dark ? 0.19 : 0.13))
      .overlay(alignment: .leading) {
        Rectangle().fill(tint).frame(width: 2)
      }
      .clipShape(RoundedRectangle(cornerRadius: 4))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help([label, row.summary].compactMap { $0 }.joined(separator: "\n"))
    .accessibilityLabel(label)
  }
}

struct AgentStatusIndicator: View {
  @Environment(\.colorScheme) private var colorScheme
  let status: AgentStatus?

  static var notification: Self { Self(nil) }

  init(_ status: AgentStatus?) {
    self.status = status
  }

  var label: String {
    switch status {
    case .needsInput: "Waiting for input"
    case .working: "Running"
    case .done: "Completed"
    case .idle: "Idle"
    case nil: "Notification"
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    Group {
      switch status {
      case .needsInput:
        Image(systemName: "questionmark.circle")
          .foregroundStyle(
            dark ? Color(red: 0.91, green: 0.63, blue: 0.30) : Color(red: 0.76, green: 0.38, blue: 0.06))
      case .working:
        Image(systemName: "ellipsis.circle")
          .foregroundStyle(
            dark ? Color(red: 0.36, green: 0.65, blue: 0.93) : Color(red: 0.24, green: 0.49, blue: 0.81))
      case .done:
        Image(systemName: "checkmark")
          .font(.system(size: 9, weight: .bold))
          .foregroundStyle(dark ? Color(white: 0.18) : .white)
          .frame(width: 17, height: 17)
          .background(
            dark ? Color(red: 0.32, green: 0.76, blue: 0.47) : Color(red: 0.16, green: 0.58, blue: 0.35),
            in: Circle())
      case .idle:
        Text("○").font(.system(size: 13))
      case nil:
        Image(systemName: "bell.circle")
      }
    }
    .font(.system(size: 17, weight: .semibold))
    .foregroundStyle(Color(white: dark ? 0.71 : 0.45))
    .frame(width: 17, height: 17)
    .fixedSize()
    .help(label)
    .accessibilityLabel(label)
  }
}

struct SidebarDragHandle: View {
  @Binding var width: CGFloat

  var body: some View {
    Color.clear
      .frame(width: 6)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(coordinateSpace: .global)
          .onChanged { value in
            width = max(140, min(400, value.location.x))
          }
      )
      .onHover { hovering in
        if hovering {
          NSCursor.resizeLeftRight.push()
        } else {
          NSCursor.pop()
        }
      }
  }
}

struct SessionRowView: View {
  @Bindable var session: MisttySession
  @Bindable var state: WindowState
  var tabBarVisible: Bool = false
  @State private var isExpanded = true
  @State private var isEditing = false
  @State private var editText = ""
  @FocusState private var editFocused: Bool
  /// One tracker per session. Cross-session drops are rejected at the
  /// payload level, so two sessions never need to coordinate.
  @State private var dropTracker = SidebarTabDropTracker()

  var isActive: Bool { state.activeSession?.id == session.id }

  var body: some View {
    DisclosureGroup(isExpanded: $isExpanded) {
      ForEach(session.tabs, id: \.sidebarID) { tab in
        let isActiveTab = isActive && session.activeTab?.id == tab.id
        SidebarTabRow(
          session: session,
          state: state,
          tab: tab,
          isActiveTab: isActiveTab,
          tabBarVisible: tabBarVisible,
          dropTracker: dropTracker
        )
      }
    } label: {
      HStack(spacing: 6) {
        Text(String(ProcessIcon.glyph(forSession: session)))
          .font(.custom(ProcessIcon.fontName, size: 12))
          .foregroundStyle(.secondary)
          .frame(width: 14, alignment: .center)
        if isEditing {
          TextField(
            "Session name", text: $editText,
            onCommit: {
              session.rename(editText.isEmpty ? nil : editText)
              finishEditing()
            }
          )
          .textFieldStyle(.plain)
          .fontWeight(isActive ? .semibold : .regular)
          .focused($editFocused)
          .onAppear { editFocused = true }
          .onExitCommand { finishEditing() }
          .onChange(of: editFocused) { _, focused in
            if !focused && isEditing {
              session.rename(editText.isEmpty ? nil : editText)
              finishEditing()
            }
          }
        } else {
          Text(session.sidebarLabel)
            .fontWeight(isActive ? .semibold : .regular)
            .onTapGesture(count: 2) { beginEditing() }
        }
        Spacer()
      }
      .padding(.leading, 8)
      .padding(.vertical, 2)
      .overlay(alignment: .leading) {
        if isActive {
          RoundedRectangle(cornerRadius: 1)
            .fill(Color.accentColor)
            .frame(width: 2)
            .padding(.vertical, 2)
        }
      }
      .contentShape(Rectangle())
      .onTapGesture {
        if isEditing { return }
        state.selectSession(session)
      }
      .contextMenu {
        Button("Rename…") { beginEditing() }
        Button("Change Directory…") {
          state.selectSession(session)
          NotificationCenter.default.post(
            name: .misttyReparentSession,
            object: nil,
            userInfo: ["sessionID": session.id]
          )
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .misttyRenameSession)) { _ in
        // Only the active session opens its inline editor on the shortcut.
        guard isActive, state.store.isActiveTerminalWindow(state: state) else { return }
        beginEditing()
      }
    }
    .animation(.easeInOut(duration: 0.15), value: isActive)
  }

  private func beginEditing() {
    editText = session.customName ?? session.sidebarLabel
    isEditing = true
  }

  private func finishEditing() {
    isEditing = false
    editFocused = false
    // Hand first responder back to the terminal so subsequent keystrokes
    // don't stay trapped in the detached NSTextField — same reason the
    // tab-rename path does this.
    state.activeSession?.activeTab?.activePane?.focusKeyboardInput()
  }
}

struct SidebarTabRow: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var session: MisttySession
  @Bindable var state: WindowState
  @Bindable var tab: MisttyTab
  let isActiveTab: Bool
  let tabBarVisible: Bool
  let dropTracker: SidebarTabDropTracker
  @State private var isEditing = false
  @State private var editText = ""
  @FocusState private var editFocused: Bool
  @State private var rowHeight: CGFloat = 0

  enum DropHover { case above, below }

  private var dropHover: DropHover? {
    dropTracker.hoveredTabID == tab.id ? dropTracker.position : nil
  }

  private var agentStatus: AgentStatus? {
    let statuses = Set(tab.panes.compactMap { $0.attention.status })
    return [AgentStatus.needsInput, .working, .done, .idle].first { statuses.contains($0) }
  }

  private var unreadTint: Color? {
    switch tab.unreadReason {
    case .completed: .completionTint(colorScheme)
    case .waiting, .notification: .orange
    case nil: nil
    }
  }

  var body: some View {
    let unread = unreadTint
    let highlight = isActiveTab ? Color.accentColor : unread
    HStack {
      Text(String(ProcessIcon.glyph(forProcessTitle: tab.activePane?.processTitle)))
        .font(.custom(ProcessIcon.fontName, size: 12))
        .foregroundStyle(unread ?? (isActiveTab ? Color.accentColor : .secondary))
        .frame(width: 14, alignment: .center)
      if isEditing {
        TextField(
          "Tab name", text: $editText,
          onCommit: {
            tab.rename(editText.isEmpty ? nil : editText)
            finishEditing()
          }
        )
        .textFieldStyle(.plain)
        .font(.system(size: 12, weight: isActiveTab ? .semibold : .regular))
        .focused($editFocused)
        .onAppear { editFocused = true }
        .onExitCommand { finishEditing() }
        .onChange(of: editFocused) { _, focused in
          if !focused && isEditing {
            tab.rename(editText.isEmpty ? nil : editText)
            finishEditing()
          }
        }
      } else {
        Text(tab.displayTitle)
          .font(.system(size: 12, weight: isActiveTab ? .semibold : .regular))
          .foregroundStyle(isActiveTab ? .primary : .secondary)
          .onTapGesture(count: 2) { beginEditing() }
      }
      if tab.zoomedPane != nil {
        Image(systemName: "arrow.down.right.and.arrow.up.left")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(isActiveTab ? .secondary : .tertiary)
          .help("Zoomed pane")
      }
      Spacer()
      if let agentStatus {
        AgentStatusIndicator(agentStatus).padding(.trailing, 4)
      }
    }
    .padding(.leading, 8)
    .padding(.vertical, 2)
    .background {
      RoundedRectangle(cornerRadius: 4)
        .fill((highlight ?? .clear).opacity(0.18))
    }
    .overlay(alignment: .leading) {
      if let stripeColor = highlight {
        RoundedRectangle(cornerRadius: 1)
          .fill(stripeColor)
          .frame(width: 2)
          .padding(.vertical, 2)
      }
    }
    .overlay(alignment: .top) {
      if dropHover == .above {
        Rectangle().fill(Color.accentColor).frame(height: 2)
      }
    }
    .overlay(alignment: .bottom) {
      if dropHover == .below {
        Rectangle().fill(Color.accentColor).frame(height: 2)
      }
    }
    .background {
      // Capture the row's pixel height so the DropDelegate can decide
      // "above" vs "below" from the drop's local y coordinate. Stored
      // in @State so SwiftUI re-renders the overlay when geometry changes.
      GeometryReader { geo in
        Color.clear
          .onAppear { rowHeight = geo.size.height }
          .onChange(of: geo.size.height) { _, h in rowHeight = h }
      }
    }
    .animation(.easeInOut(duration: 0.15), value: isActiveTab)
    .contentShape(Rectangle())
    .onTapGesture {
      if isEditing { return }
      if state.store.replica == nil { state.activeSession = session }
      session.selectTab(tab)
    }
    .onDrag {
      // Tab id alone is enough — MisttyTab IDs are globally unique. The
      // source session id is stamped into the shared var so drop
      // delegates on other sessions can suppress their indicator
      // synchronously; the payload itself only carries the tab id.
      let payload = "\(sidebarTabDragPrefix)\(tab.id)" as NSString
      let provider = NSItemProvider(object: payload)
      provider.suggestedName = tab.displayTitle
      sidebarDragSourceSessionID = session.id
      return provider
    }
    .onDrop(
      of: [UTType.utf8PlainText.identifier],
      delegate: SidebarTabDropDelegate(
        rowHeight: rowHeight,
        targetTabID: tab.id,
        ownerSessionID: session.id,
        tracker: dropTracker,
        onConfirmed: { droppedTabID, insertAfter in
          reorderDroppedTab(droppedTabID, insertAfter: insertAfter)
        }
      )
    )
    .onReceive(NotificationCenter.default.publisher(for: .misttyRenameTab)) { _ in
      // When the tab bar is visible its TabBarItem owns the rename
      // editor. The sidebar only picks up the shortcut when the tab
      // bar is hidden, so the menu/shortcut works everywhere.
      guard !tabBarVisible, isActiveTab, state.store.isActiveTerminalWindow(state: state) else { return }
      beginEditing()
    }
  }

  /// Reorder a tab dropped onto this row. Same-session only — cross-session
  /// moves are deferred; the firstIndex lookup naturally rejects them by
  /// returning nil for tab ids that aren't in this session.
  ///
  /// `move(fromOffsets:toOffset:)` treats `toOffset` as the BOUNDARY in
  /// the original (pre-removal) array. "Insert above target" = boundary
  /// at the target's index. "Insert below target" = boundary at index+1
  /// — including the "drop on the last row's lower half ⇒ move to very
  /// end" case (toOffset = tabs.count).
  fileprivate func reorderDroppedTab(_ droppedTabID: Int, insertAfter: Bool) {
    guard let src = session.tabs.firstIndex(where: { $0.id == droppedTabID }),
          let dst = session.tabs.firstIndex(where: { $0.id == tab.id }),
          src != dst
    else { return }
    let toOffset = insertAfter ? dst + 1 : dst
    session.moveTabs(from: IndexSet(integer: src), to: toOffset)
  }

  private func beginEditing() {
    editText = tab.displayTitle
    isEditing = true
  }

  private func finishEditing() {
    isEditing = false
    editFocused = false
    // Hand first responder back to the terminal so subsequent
    // keystrokes don't stay trapped in the detached NSTextField.
    tab.activePane?.focusKeyboardInput()
  }
}

/// Handles the drop side of sidebar tab reordering. Lives outside the
/// row so `DropInfo.location` (which is in the receiver's coordinate
/// space) can be compared against the row's captured pixel height and
/// the visual insertion bar can flip between `.above` and `.below`.
/// The closure-based `.onDrop(of:isTargeted:perform:)` doesn't expose
/// the drop location, hence the delegate form.
struct SidebarTabDropDelegate: DropDelegate {
  let rowHeight: CGFloat
  let targetTabID: Int
  let ownerSessionID: Int
  let tracker: SidebarTabDropTracker
  /// Called after the async NSItemProvider load resolves to a tab id.
  /// `insertAfter` is captured at performDrop time so a late hover
  /// update can't change which side of the row the drop lands on.
  let onConfirmed: (_ droppedTabID: Int, _ insertAfter: Bool) -> Void

  func validateDrop(info: DropInfo) -> Bool {
    isSameSessionDrag && info.hasItemsConforming(to: [.utf8PlainText])
  }

  func dropEntered(info: DropInfo) {
    guard isSameSessionDrag else { return }
    tracker.hoveredTabID = targetTabID
    tracker.position = hover(for: info)
  }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    // Cross-session: suppress the indicator AND signal "no drop here"
    // so macOS shows the forbidden-drop cursor. Cross-session moves
    // are intentionally a no-op today.
    guard isSameSessionDrag else {
      return DropProposal(operation: .forbidden)
    }
    // Only mutate when we're *already* the hovered row. A trailing
    // tick that fires after performDrop has cleared hoveredTabID
    // would otherwise un-clear the indicator. dropEntered is the
    // only path that legitimately claims this row.
    if tracker.hoveredTabID == targetTabID {
      let next = hover(for: info)
      if tracker.position != next { tracker.position = next }
    }
    return DropProposal(operation: .move)
  }

  func dropExited(info: DropInfo) {
    if tracker.hoveredTabID == targetTabID {
      tracker.hoveredTabID = nil
    }
  }

  func performDrop(info: DropInfo) -> Bool {
    guard isSameSessionDrag else { return false }
    let insertAfter = hover(for: info) == .below
    tracker.hoveredTabID = nil
    let providers = info.itemProviders(for: [.utf8PlainText])
    loadSidebarTabIDPayload(from: providers) { droppedTabID in
      onConfirmed(droppedTabID, insertAfter)
    }
    return true
  }

  private var isSameSessionDrag: Bool {
    sidebarDragSourceSessionID == ownerSessionID
  }

  private func hover(for info: DropInfo) -> SidebarTabRow.DropHover {
    // Before GeometryReader has reported a height (first frame after
    // mount), default to .above so we never show a bottom bar on a
    // zero-height row. Once rowHeight stabilizes the next dropUpdated
    // corrects it.
    guard rowHeight > 0 else { return .above }
    return info.location.y < rowHeight / 2 ? .above : .below
  }
}

/// Free function so the drop delegate (which isn't a member of the row)
/// can call it. The NSItemProvider load is async; the inner hop back
/// to the main actor is the SwiftUI-safe place to mutate session state.
@MainActor
fileprivate func loadSidebarTabIDPayload(
  from providers: [NSItemProvider],
  then handler: @escaping @MainActor (Int) -> Void
) {
  guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) })
  else { return }
  _ = provider.loadObject(ofClass: NSString.self) { object, _ in
    // Materialize to Swift String inside the background callback so the
    // main-actor hop only ships a Sendable payload across the boundary.
    let raw: String? = (object as? NSString) as String?
    DispatchQueue.main.async {
      guard let str = raw,
            str.hasPrefix(sidebarTabDragPrefix),
            let id = Int(str.dropFirst(sidebarTabDragPrefix.count))
      else { return }
      handler(id)
    }
  }
}
