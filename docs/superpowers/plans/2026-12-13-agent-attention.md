# Agent status and attention Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Review outstanding work across windows, jump to its originating split, and expose the same state to scripts.

**Architecture:** MisttyPane owns ephemeral agent and notification state. WindowsStore derives global ordered rows and coordinates final focus. The CLI and bundled wrappers publish structured events through existing IPC.

**Tech Stack:** Swift 6 package, macOS 14+, AppKit, SwiftUI Observation, libghostty, TOMLKit, ArgumentParser, XCTest, shell.

**Spec:** [Approved design](../specs/2026-12-13-agent-attention-design.md)

## Global Constraints

- Read the design and AGENTS.md. Leave PLAN.md and vendor changes alone. Run `just setup-worktree` after creating a secondary worktree.
- No restored attention, prompt analysis, message history, remote injection, nested tracking, new scrollback or watch API.
- All UI actions stay keyboard accessible. Compact Attention is global. Sessions stay local. Keep BEL separate.
- Defaults are `next_attention = cmd+shift+j`, `[ui].show_attention_toolbar = true`, and both `[integrations]` booleans true.
- Never edit global agent settings, bypass hook review, or launch twice on failure. Test real harnesses in isolated profiles.
- Use one connected plan. Tasks 1–5 deliver OSC navigation, 6–7 add script reporting, 8–10 supply automatic integrations. No new dependencies.

## Review Focus

1. When a jump raises another window, its previously selected split stays unread (3).
2. A reviewed middle row disappears without resetting the next jump to the top (2).
3. A background event during picker use preserves the selected item and Enter target (5).
4. A late callback cannot clear another launch, even after restoring the same numeric pane ID (6).
5. A wrapper symlink earlier in PATH cannot cause recursion or lose empty arguments (8).

---

## File map and test conventions

Each task lists its owned files in order of use. Tests under MisttyTests use XCTest, @testable import Mistty and MisttyShared, with @MainActor for model and UI tests. Assertions below are test bodies or excerpts. For model fixtures use WindowsStore(), createWindow(), createSession(name:directory:) with /tmp, activeTab! and activePane!. Create siblings with splitActivePane(direction: .horizontal). Use real pane IDs. Never allocate a terminal surface for a pure test.

Run the listed check twice per task, first expecting failure for the new behavior and then exit 0. Redirect both streams to a fresh temporary log and inspect only errors and totals. For example:

```sh
log=$(mktemp)
swift test --filter PaneAttentionTests >"$log" 2>&1
result=$?
grep -E 'error:|failed|Executed|passed' "$log" | tail -12
test "$result" -eq 0
```

Commit only the task files after checking the diff.

### Task 1: Reduce pane events

**Files**

- Create `MisttyShared/Models/AgentStatus.swift`, `Mistty/Models/PaneAttention.swift`
- Modify `Mistty/Models/MisttyPane.swift`
- Test `MisttyTests/Models/PaneAttentionTests.swift`

**Interfaces**

- Consumes MisttyPane(id: Int), clampNotificationText(_:limit:)
- Produces AgentStatus: String, Codable, Sendable with idle, working, needsInput = "needs-input", done. PaneAttention.apply(_ event: AttentionEvent, viewed: Bool, sequence: UInt64), unread: Bool, needsAttention: Bool, order: UInt64?. MisttyPane.attention defaults empty. Make shared types and initializers public.

- [ ] Write the failing test in `PaneAttentionTests`.

```swift
func testReviewAndIndependentReasons() {
  var a = PaneAttention()
  a.apply(.agent("codex", .needsInput), viewed: true, sequence: 1)
  XCTAssertTrue(a.needsAttention)
  XCTAssertFalse(a.unread)
  a.apply(.osc("build", "failed"), viewed: false, sequence: 2)
  a.apply(.agent("codex", .working), viewed: false, sequence: 3)
  XCTAssertEqual(a.order, 1)
  a.apply(.review, viewed: true, sequence: 4)
  XCTAssertNil(a.order)
  a.apply(.agent("codex", .done), viewed: false, sequence: 5)
  a.apply(.review, viewed: true, sequence: 6)
  a.apply(.agent("codex", .done), viewed: false, sequence: 7)
  XCTAssertEqual(a.status, .done)
  XCTAssertFalse(a.needsAttention)
  a.apply(.exit, viewed: false, sequence: 8)
  XCTAssertNil(a.status)
}
```

- [ ] Run `swift test --filter PaneAttentionTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Define AttentionEvent.agent(String, AgentStatus), .osc(String, String), .review and .exit. Store optional agent, status, notificationTitle and notificationBody plus agentUnread. Clamp OSC fields to 256 characters and replace on repeat. A viewed OSC leaves no pending payload.
- [ ] Implement the design transition table. Assign order only on entry, clear on last reason removed. Ignore repeated agent reports. Review clears both unread reasons, leaving waiting active. Keep all fields out of snapshots.
- [ ] Repeat `swift test --filter PaneAttentionTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- MisttyShared/Models/AgentStatus.swift Mistty/Models/PaneAttention.swift Mistty/Models/MisttyPane.swift MisttyTests/Models/PaneAttentionTests.swift
git commit -m "Reduce pane events" -- MisttyShared/Models/AgentStatus.swift Mistty/Models/PaneAttention.swift Mistty/Models/MisttyPane.swift MisttyTests/Models/PaneAttentionTests.swift
```

### Task 2: Derive global rows and stable cycling

**Files**

- Create `Mistty/Models/WindowsStore+Attention.swift`
- Modify `Mistty/Models/WindowsStore.swift`, `Mistty/Models/MisttyTab.swift`
- Test `MisttyTests/Models/AttentionOrderTests.swift`

**Interfaces**

- Consumes PaneAttention.apply(_:viewed:sequence:), WindowsStore.pane(byId:)
- Produces WindowsStore.record(_ event: AttentionEvent, paneID: Int, viewed: Bool), attentionRows: [AttentionRow], attentionCounts: AttentionCounts, nextAttentionID(focused: Int?) -> Int?, MisttyTab.hasUnread: Bool.

- [ ] Write the failing test in `AttentionOrderTests`.

```swift
func testMiddleReviewKeepsPlace() {
  for (p,s) in [(a,AgentStatus.needsInput),(b,.done),(c,.needsInput)] {
    store.record(.agent("claude",s), paneID:p.id, viewed:false)
  }
  store.record(.review, paneID:b.id, viewed:true)
  XCTAssertEqual(store.attentionRows.map(\.id), [a.id,c.id])
  XCTAssertEqual(store.nextAttentionID(focused:b.id), c.id)
  XCTAssertEqual(store.nextAttentionID(focused:c.id), a.id)
  XCTAssertEqual(store.attentionCounts.completed, 1)
}
```

- [ ] Run `swift test --filter AttentionOrderTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Use two windows with a and b as siblings and c in the other window. Define Equatable AttentionRow with Int id, windowID, String title, session, optional agent, status, summary, Bool unread and UInt64 order. Use processTitle or tab.displayTitle. Compute waiting, running, completed and tracked counts from all tab panes including idle and reviewed done.
- [ ] Keep a monotonic counter and optional (paneID, order) cursor on WindowsStore. On review save the removed sequence until focus changes. Choose first higher order, wrap once, exclude current. Resolve rows live after moves and closure. Use tab.hasBell or any unread pane for hasUnread and Dock tab count. Refresh the badge on record and structural removal.
- [ ] Add testMoveCloseRestore with XCTAssertEqual(store.attentionRows.first?.windowID, destination.id) after reparenting and XCTAssertTrue(store.attentionRows.isEmpty) after closure and fresh restoration. Assert XCTAssertNil(store.nextAttentionID(focused:a.id)) when only a waits.
- [ ] Repeat `swift test --filter AttentionOrderTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Mistty/Models/WindowsStore+Attention.swift Mistty/Models/WindowsStore.swift Mistty/Models/MisttyTab.swift MisttyTests/Models/AttentionOrderTests.swift
git commit -m "Derive global rows and stable cycling" -- Mistty/Models/WindowsStore+Attention.swift Mistty/Models/WindowsStore.swift Mistty/Models/MisttyTab.swift MisttyTests/Models/AttentionOrderTests.swift
```

### Task 3: Route OSC and focus the final split

**Files**

- Create `Mistty/Services/AttentionFocus.swift`
- Modify `Mistty/Services/NotificationService.swift`, `Mistty/Views/Terminal/TerminalSurfaceView.swift`, `Mistty/App/ContentView.swift`, `Mistty/Views/TabBar/TabBarView.swift`, `Mistty/Views/Sidebar/SidebarView.swift`
- Test `MisttyTests/Services/AttentionFocusTests.swift`

**Interfaces**

- Consumes WindowsStore.record(_:paneID:viewed:), MisttyTab.focusPane(_:), isUserViewingTab(appActive:windowActive:sessionActive:tabActive:)
- Produces WindowsStore.viewedPaneID: Int?, reviewFocusedPane(), focusAttention(paneID: Int). AttentionFocus.reviewable(selected: Int?, responder: Int?, target: Int?) -> Int?.

- [ ] Write the failing test in `AttentionFocusTests`.

```swift
func testJumpDoesNotReviewTransientSelection() {
  XCTAssertNil(AttentionFocus.reviewable(selected:1,responder:1,target:2))
  XCTAssertNil(AttentionFocus.reviewable(selected:2,responder:1,target:2))
  XCTAssertEqual(AttentionFocus.reviewable(selected:2,responder:2,target:2),2)
  XCTAssertNil(AttentionFocus.reviewable(selected:2,responder:nil,target:nil))
}
```

- [ ] Run `swift test --filter AttentionFocusTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Require active app, key tracked window and actual terminal responder matching the selected split. Coalesce responder, key, app and selection changes on the main actor after AppKit finishes. Suppress intermediate reviews during jumps. Release the guard on success, stale target, cancelled focus or window closure.
- [ ] In NotificationService retain the enabled gate, unresolved fallback, limits, threading and banner policy. Record OSC before authorization. Suppress only for the viewed pane. Keep BEL writes and tab clears independent. Read hasUnread in tab/sidebar highlighting. Route banner clicks through focusAttention and ignore dismissals.
- [ ] Resolve by ID again, hide the covering popup without closing, unzoom a different split, select session/tab and pane, restore minimized window, bring forward, then call focusPane after layout. Manually send printf '\\033]9;test\\007' from a delayed background split and repeat with OSC 777. Confirm sibling unread survives, including denied banners, dismissed banners and reactivation.
- [ ] Repeat `swift test --filter AttentionFocusTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Mistty/Services/AttentionFocus.swift Mistty/Services/NotificationService.swift Mistty/Views/Terminal/TerminalSurfaceView.swift Mistty/App/ContentView.swift Mistty/Views/TabBar/TabBarView.swift Mistty/Views/Sidebar/SidebarView.swift MisttyTests/Services/AttentionFocusTests.swift
git commit -m "Route OSC and focus the final split" -- Mistty/Services/AttentionFocus.swift Mistty/Services/NotificationService.swift Mistty/Views/Terminal/TerminalSurfaceView.swift Mistty/App/ContentView.swift Mistty/Views/TabBar/TabBarView.swift Mistty/Views/Sidebar/SidebarView.swift MisttyTests/Services/AttentionFocusTests.swift
```

### Task 4: Expose Review, compact sidebar and optional toolbar

**Files**

- Create `Mistty/Views/Sidebar/AttentionToolbar.swift`
- Modify `Mistty/Config/MisttyConfig.swift`, `Mistty/Config/ShortcutAction.swift`, `Mistty/App/MisttyApp.swift`, `Mistty/App/WindowCommand.swift`, `Mistty/App/ContentView.swift`, `Mistty/Views/Sidebar/SidebarView.swift`
- Test `MisttyTests/Config/AttentionUITests.swift`

**Interfaces**

- Consumes WindowsStore.attentionRows, attentionCounts, nextAttentionID(focused:), focusAttention(paneID:)
- Produces UIConfig.showAttentionToolbar: Bool, ShortcutAction.nextAttention, WindowCommand.nextAttention, AttentionToolbar.visible(enabled: Bool, tracked: Int, pending: Int) -> Bool.

- [ ] Write the failing test in `AttentionUITests`.

```swift
func testOptionalToolbar() throws {
  XCTAssertTrue(try MisttyConfig.parse("").ui.showAttentionToolbar)
  XCTAssertFalse(try MisttyConfig.parse("[ui]\nshow_attention_toolbar=false").ui.showAttentionToolbar)
  XCTAssertFalse(AttentionToolbar.visible(enabled:false,tracked:2,pending:1))
  XCTAssertFalse(AttentionToolbar.visible(enabled:true,tracked:0,pending:0))
  XCTAssertTrue(AttentionToolbar.visible(enabled:true,tracked:0,pending:1))
  XCTAssertEqual(ShortcutAction.defaults[.nextAttention], [Chord("cmd+shift+j")!])
}
```

- [ ] Run `swift test --filter AttentionUITests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Parse and serialize the UI boolean. Round-trip false via the temporary config pattern in UIConfigTests. Mirror sessionManager registration, notification bridge and menu wiring for next_attention. Route one command to the key window, resolving global next ID before activating another window.
- [ ] Add ATTENTION with count only when nonempty, then SESSIONS. Keep .onMove on sessions only. Show one compact button per pane with waiting ◉ orange, completion ✓ green or generic dot, unread marker, ↗ for remote windows and accessible context. Keep local tab names and prioritize waiting over working ● blue over done over idle.
- [ ] Insert the toolbar conditionally below the entire window using live config. Show global waiting, running and completed counts with Switch and Review buttons bound to existing actions. Drop configured shortcut hints first at narrow widths. Reload false with pending work and verify reclaimed terminal space, keyboard access, remapping and sidebar drag behavior.
- [ ] Repeat `swift test --filter AttentionUITests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Mistty/Views/Sidebar/AttentionToolbar.swift Mistty/Config/MisttyConfig.swift Mistty/Config/ShortcutAction.swift Mistty/App/MisttyApp.swift Mistty/App/WindowCommand.swift Mistty/App/ContentView.swift Mistty/Views/Sidebar/SidebarView.swift MisttyTests/Config/AttentionUITests.swift
git commit -m "Expose Review, compact sidebar and optional toolbar" -- Mistty/Views/Sidebar/AttentionToolbar.swift Mistty/Config/MisttyConfig.swift Mistty/Config/ShortcutAction.swift Mistty/App/MisttyApp.swift Mistty/App/WindowCommand.swift Mistty/App/ContentView.swift Mistty/Views/Sidebar/SidebarView.swift MisttyTests/Config/AttentionUITests.swift
```

### Task 5: Add a live Attention group to the picker

**Files**

- Modify `Mistty/Views/SessionManager/SessionManagerViewModel.swift`, `Mistty/Views/SessionManager/SessionManagerView.swift`, `Mistty/App/ContentView.swift`
- Test `MisttyTests/Views/AttentionPickerTests.swift`

**Interfaces**

- Consumes WindowsStore.attentionRows, focusAttention(paneID:), SessionManagerViewModel.load() async
- Produces SessionManagerItem.attention(AttentionRow), SessionManagerViewModel.refreshAttention(_ rows: [AttentionRow]).

- [ ] Write the failing test in `AttentionPickerTests`.

```swift
func testLiveSelectionAndFilter() async {
  await vm.load()
  vm.refreshAttention([fixWaiting, completed])
  vm.updateQuery("is:waiting fix")
  XCTAssertEqual(vm.filteredItems.map(\.id), ["attention-2"])
  vm.refreshAttention([earlierWaiting, fixWaiting])
  XCTAssertEqual(vm.filteredItems[vm.selectedIndex].id, "attention-2")
  vm.updateQuery("is:waiting missing")
  XCTAssertTrue(vm.filteredItems.isEmpty)
}
```

- [ ] Run `swift test --filter AttentionPickerTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Use vm.refreshAttention after load to seed fixWaiting (pane 2, title Fix restoration) and a completed match before updating the query. Both waiting fixtures match fix. Stub recent directories and SSH hosts. Preserve normal default selection and leave the empty filter safe for moveDown and Enter.
- [ ] Handle attention in all enum switches. Maintain separate prepared targets for rows and existing results. Match tokens against title, session, agent and summary, retain queue order, avoid frecency writes. Parse only a leading standalone is:waiting, suppress other categories and new-session fallback there.
- [ ] Observe row changes while open, preserve selected ID on refresh and clamp on removal. Add a group heading outside keyboard indices. On Enter dismiss the picker before jumping, suppress old-window refocus. Verify stale results cannot activate another pane.
- [ ] Repeat `swift test --filter AttentionPickerTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Mistty/Views/SessionManager/SessionManagerViewModel.swift Mistty/Views/SessionManager/SessionManagerView.swift Mistty/App/ContentView.swift MisttyTests/Views/AttentionPickerTests.swift
git commit -m "Add a live Attention group to the picker" -- Mistty/Views/SessionManager/SessionManagerViewModel.swift Mistty/Views/SessionManager/SessionManagerView.swift Mistty/App/ContentView.swift MisttyTests/Views/AttentionPickerTests.swift
```

### Task 6: Bind agent reports to a live launch

**Files**

- Create `Mistty/Services/AgentLaunch.swift`, `MisttyShared/Models/PaneIdentity.swift`
- Modify `Mistty/Models/MisttyPane.swift`, `Mistty/Views/Terminal/TerminalSurfaceView.swift`, `Mistty/Services/IPCListener.swift`, `Mistty/Services/IPCService.swift`
- Test `MisttyTests/Services/AgentLaunchTests.swift`

**Interfaces**

- Consumes WindowsStore.record(_:paneID:viewed:), viewedPaneID, MisttyPane.foregroundPgid
- Produces PaneIdentity(id: Int, instance: UUID), AgentLaunch(identity: PaneIdentity, generation: UUID, pid: pid_t), AgentLaunch.accepts(_ identity: PaneIdentity, generation: UUID) -> Bool. IPC methods registerAgent, reportAgent, endAgent.

- [ ] Write the failing test in `AgentLaunchTests`.

```swift
func testLateCallback() {
  let first = PaneIdentity(id:4, instance:UUID())
  let restored = PaneIdentity(id:4, instance:UUID())
  let launch = AgentLaunch(identity:first,generation:UUID(),pid:42)
  XCTAssertFalse(launch.accepts(restored,generation:launch.generation))
  XCTAssertFalse(launch.accepts(first,generation:UUID()))
  XCTAssertTrue(launch.accepts(first,generation:launch.generation))
}
```

- [ ] Run `swift test --filter AgentLaunchTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Create a fresh UUID per MisttyPane. Pass identity into TerminalSurfaceView.init before surface creation because view.pane is assigned afterward. Extend the ghostty env array with MISTTY_PANE_ID, MISTTY_PANE_INSTANCE and MISTTY_BIN_DIR from Bundle.main.resourceURL/bin. Preserve MISTTY_SOCKET and keep every C string alive through ghostty_surface_new.
- [ ] Route all three methods on the main actor. Require positive paneId, matching instance and generation UUID strings. Registration also takes pid and agent, validates a live process, replaces any previous launch and clears only agent state. Keep launch ownership on the pane. reportAgent takes status and uses viewedPaneID. endAgent invalidates the matching launch.
- [ ] Watch the exec-preserved PID with DispatchSource.makeProcessSource for exit. Check liveness after arming, recheck generation on delivery and cancel on replacement or releaseResources(). Test registration alone with XCTAssertNil(pane.attention.status), stale end after replacement with XCTAssertEqual(pane.attention.status,.working), and matching exit with XCTAssertNil(pane.attention.status).
- [ ] Repeat `swift test --filter AgentLaunchTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Mistty/Services/AgentLaunch.swift MisttyShared/Models/PaneIdentity.swift Mistty/Models/MisttyPane.swift Mistty/Views/Terminal/TerminalSurfaceView.swift Mistty/Services/IPCListener.swift Mistty/Services/IPCService.swift MisttyTests/Services/AgentLaunchTests.swift
git commit -m "Bind agent reports to a live launch" -- Mistty/Services/AgentLaunch.swift MisttyShared/Models/PaneIdentity.swift Mistty/Models/MisttyPane.swift Mistty/Views/Terminal/TerminalSurfaceView.swift Mistty/Services/IPCListener.swift Mistty/Services/IPCService.swift MisttyTests/Services/AgentLaunchTests.swift
```

### Task 7: Expose script reporting and query fields

**Files**

- Modify `MisttyShared/Models/PaneResponse.swift`, `Mistty/Services/IPCListener.swift`, `Mistty/Services/IPCService.swift`, `MisttyCLI/Commands/PaneCommand.swift`
- Test `MisttyTests/Services/PaneStatusTests.swift`

**Interfaces**

- Consumes AgentStatus, MisttyPane.foregroundPgid, MisttyIPCService.paneResponse, WindowsStore.record(_:paneID:viewed:)
- Produces `pane status <status> [--pane <id>]`, setPaneStatus(paneId: Int, status: AgentStatus, reply: @escaping (Data?, Error?) -> Void). PaneResponse optional agent, status, unread, needsAttention, notificationTitle, notificationBody.

- [ ] Write the failing test in `PaneStatusTests`.

```swift
func testOldReplyAndWireValues() throws {
  let old = try JSONDecoder().decode(PaneResponse.self,from:Data(#"{"id":1,"window":2}"#.utf8))
  XCTAssertNil(old.status)
  XCTAssertEqual(AgentStatus.needsInput.rawValue,"needs-input")
  XCTAssertNil(AgentStatus(rawValue:"busy"))
}
```

- [ ] Run `swift test --filter PaneStatusTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Keep optional response defaults compatible with old decoders. Populate the same fields in get/list, leave tab scope unchanged, and append readable state to table rows. Exercise both replies via IPCServiceTests callback pattern with XCTAssertEqual(reply.needsAttention,true) and XCTAssertEqual(reply.unread,false) after visiting a waiting pane.
- [ ] Implement the ArgumentParser command and IPC listener. Prefer explicit --pane, otherwise validate MISTTY_PANE_ID and inherited instance, reject zero, closed and unknown IDs. No front-pane fallback. For manual status use agent name manual, bind to the targeted shell’s foreground process group and expire when it ends. Do not displace a live harness with an unrelated reporter. Verify a parent script can report while alive and its child CLI exiting does not clear it.
- [ ] Repeat `swift test --filter PaneStatusTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- MisttyShared/Models/PaneResponse.swift Mistty/Services/IPCListener.swift Mistty/Services/IPCService.swift MisttyCLI/Commands/PaneCommand.swift MisttyTests/Services/PaneStatusTests.swift
git commit -m "Expose script reporting and query fields" -- MisttyShared/Models/PaneResponse.swift Mistty/Services/IPCListener.swift Mistty/Services/IPCService.swift MisttyCLI/Commands/PaneCommand.swift MisttyTests/Services/PaneStatusTests.swift
```

### Task 8: Package opt-in command paths and automatic wrappers

**Files**

- Create `Integrations/bin/claude`, `Integrations/bin/codex`, `Integrations/launch`, `MisttyCLI/Commands/AgentCommand.swift`
- Modify `justfile`, `Mistty/Config/MisttyConfig.swift`, `Mistty/Views/Terminal/TerminalSurfaceView.swift`, `MisttyCLI/MisttyCLI.swift`
- Test `MisttyTests/Config/AgentWrapperTests.swift`

**Interfaces**

- Consumes PaneIdentity, registerAgent, IPCClient.call(_:_:), MisttyConfig.parse(_:)
- Produces IntegrationConfig.claude and .codex: Bool. Contents/Resources/bin/{claude,codex}, Resources/shims/{claude/claude,codex/codex}. Internal mistty-cli agent register AGENT PID prints a new generation UUID on success.

- [ ] Write the failing test in `AgentWrapperTests`.

```swift
func testWrapperForwarding() throws {
  let r = try runFake(["a b","","*","--","-q"])
  XCTAssertEqual(r.arguments,["a b","","*","--","-q"])
  XCTAssertEqual(r.exit,37)
  XCTAssertTrue(try MisttyConfig.parse("").integrations.claude)
  XCTAssertFalse(try MisttyConfig.parse("[integrations]\ncodex=false").integrations.codex)
}
```

- [ ] Run `swift test --filter AgentWrapperTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Build runFake(_ args: [String]) throws -> (arguments: [String], exit: Int32) in the test using Process, a temporary fake executable emitting NUL-separated arguments, duplicate shim symlinks then fake directory on PATH, and isolated environment. Add missing-target exit 127, explicit override, pass-through --version, no socket, recursive entry and disabled automatic path cases.
- [ ] Parse and save both booleans. In both justfile recipes before signing copy Integrations contents preserving executable bits, create per-command shim links, and prepend enabled shim directories only to new surface PATH. Verify /bin/zsh -l resolution inside packaged Mistty, dev/release separation and direct invocation with automatic wrapping off.
- [ ] Implement a shared Bash launcher reached via MISTTY_BIN_DIR or the resolved bundle entry path. Honor absolute MISTTY_REAL_CLAUDE and MISTTY_REAL_CODEX, skip same-file candidates, remove own shims for lookup and guard reentry. Use arrays and exec. Pass through outside Mistty, nested, utility, print or exec modes. Support interactive and resume. Missing integration resources must fall through once.
- [ ] Register with the shell PID before exec only for prepared integrations. Use IPCClient.call directly without app auto-launch. Bound the private helper with a one-second timeout that exits without printing a generation on failure. Export MISTTY_AGENT_GENERATION from register. On failure exec the original argv unchanged. Validate signal delivery, arguments and missing agent fallback.
- [ ] Repeat `swift test --filter AgentWrapperTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- Integrations/bin/claude Integrations/bin/codex Integrations/launch MisttyCLI/Commands/AgentCommand.swift justfile Mistty/Config/MisttyConfig.swift Mistty/Views/Terminal/TerminalSurfaceView.swift MisttyCLI/MisttyCLI.swift MisttyTests/Config/AgentWrapperTests.swift
git commit -m "Package opt-in command paths and automatic wrappers" -- Integrations/bin/claude Integrations/bin/codex Integrations/launch MisttyCLI/Commands/AgentCommand.swift justfile Mistty/Config/MisttyConfig.swift Mistty/Views/Terminal/TerminalSurfaceView.swift MisttyCLI/MisttyCLI.swift MisttyTests/Config/AgentWrapperTests.swift
```

### Task 9: Map lifecycle events and bundle Claude hooks

**Files**

- Create `MisttyShared/Models/AgentHook.swift`, `Integrations/plugins/claude/.claude-plugin/plugin.json`, `Integrations/plugins/claude/hooks/hooks.json`
- Modify `Mistty/Services/AgentLaunch.swift`, `Mistty/Services/IPCService.swift`, `Mistty/Services/IPCListener.swift`, `Integrations/launch`, `MisttyCLI/Commands/AgentCommand.swift`
- Test `MisttyTests/Services/AgentHookTests.swift`

**Interfaces**

- Consumes AgentStatus, reportAgent, endAgent, MISTTY_AGENT_GENERATION
- Produces AgentHook.action(agent: String, input: Data) throws -> HookAction? with .status(AgentStatus) or .end. Internal mistty-cli agent hook AGENT reads JSON on stdin.

- [ ] Write the failing test in `AgentHookTests`.

```swift
func testClaudeEvents() throws {
  func event(_ name: String) throws -> HookAction? {
    try AgentHook.action(agent:"claude",input:Data("{\"hook_event_name\":\"\(name)\"}".utf8))
  }
  XCTAssertEqual(try event("SessionStart"),.status(.idle))
  XCTAssertEqual(try event("PermissionRequest"),.status(.needsInput))
  XCTAssertEqual(try event("Stop"),.status(.done))
  XCTAssertEqual(try event("SessionEnd"),.end)
  XCTAssertNil(try event("SubagentStop"))
}
```

- [ ] Run `swift test --filter AgentHookTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Decode only event, session, nesting, interruption and tool metadata. Drop unknown, nested and mismatched sessions. Add an optional sessionID to reportAgent and endAgent, binding the first root session identifier to the launch in AgentLaunch. Map UserPromptSubmit and resumed tool activity to working. Use structured permission events and only verified question triggers for needs-input. Treat interrupt as idle and ordinary turn stop as done. Never log stdin. Hook commands fail quietly with no model-facing output.
- [ ] Add the local plugin using quoted bundled CLI paths from the environment and --plugin-dir on normal and resumed launches. Keep caller --settings, plugins and unrelated hooks. Test --init-only with isolated CLAUDE_CONFIG_DIR, existing hook marker and custom settings marker. Confirm all three run once.
- [ ] Manually verify a real prompt, allow, deny, cancel, next prompt, resume and forced exit. Confirm two agents in one directory stay independent. Require permission recovery before enabling the mapping. Omit optional question triggers lacking recovery.
- [ ] Repeat `swift test --filter AgentHookTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- MisttyShared/Models/AgentHook.swift Integrations/plugins/claude/.claude-plugin/plugin.json Integrations/plugins/claude/hooks/hooks.json Mistty/Services/AgentLaunch.swift Mistty/Services/IPCService.swift Mistty/Services/IPCListener.swift Integrations/launch MisttyCLI/Commands/AgentCommand.swift MisttyTests/Services/AgentHookTests.swift
git commit -m "Map lifecycle events and bundle Claude hooks" -- MisttyShared/Models/AgentHook.swift Integrations/plugins/claude/.claude-plugin/plugin.json Integrations/plugins/claude/hooks/hooks.json Mistty/Services/AgentLaunch.swift Mistty/Services/IPCService.swift Mistty/Services/IPCListener.swift Integrations/launch MisttyCLI/Commands/AgentCommand.swift MisttyTests/Services/AgentHookTests.swift
```

### Task 10: Inject reviewed Codex hooks and verify the combined feature

**Files**

- Create `MisttyShared/Models/CodexHookArguments.swift`
- Modify `Integrations/launch`, `MisttyShared/Models/AgentHook.swift`, `MisttyCLI/Commands/AgentCommand.swift`, `README.md`
- Test `MisttyTests/Services/CodexHookTests.swift`

**Interfaces**

- Consumes AgentHook.action(agent:input:), mistty-cli agent hook codex, registerAgent
- Produces CodexHookArguments.make(argv: [String]) -> [String] and internal mistty-cli agent codex-args emitting one NUL-delimited argument at a time.

- [ ] Write the failing test in `CodexHookTests`.

```swift
func testStableHookArguments() {
  let args = CodexHookArguments.make(argv:[])
  XCTAssertEqual(args,CodexHookArguments.make(argv:["resume","--last"]))
  XCTAssertTrue(args.contains { $0.hasPrefix("hooks.SessionStart=") })
  XCTAssertFalse(args.joined().contains("bypass-hook-trust"))
  XCTAssertTrue(CodexHookArguments.make(argv:["exec","task"]).isEmpty)
}
```

- [ ] Run `swift test --filter CodexHookTests`. Confirm the new test fails for the missing behavior or interface.
- [ ] Build invocation-only -c hooks.Event arrays with fixed command strings referencing the bundled CLI through the environment. Keep pane and generation out of command text. Preserve unrelated configuration and skip conflicting explicit event definitions. Cover both -c and --config, including assignment forms. Add XCTAssertFalse(overrides.contains { $0.hasPrefix("hooks.Stop=") }) for a caller-supplied Stop hook.
- [ ] Add Codex event fixtures for the Task 9 transitions, including Interrupt → idle, SessionEnd → end and nested turns ignored. Read generated argv without eval, prepend before resume and preserve original arguments. Validate failure fallback. Check isolated CODEX_HOME app-server hooks/list with an existing hooks.json, two pane IDs, stable hashes, and no duplicate entries.
- [ ] Verify ordinary interactive and resumed sessions after manual /hooks review, never approving on the user’s behalf. Verify denied or pending review leaves the agent usable. Exercise permission approval, denial, interruption, completion and abnormal exit. Record observed approval persistence and unsupported events without assuming one-time trust.
- [ ] Document config, wrappers and overrides, /hooks review, session and pane behavior, toolbar hiding, shortcuts, is:waiting and pane status/query examples in README.md. Run the release checks below before committing.
- [ ] Repeat `swift test --filter CodexHookTests`. Expect zero failures.
- [ ] Commit the verified change.

```sh
git add -- MisttyShared/Models/CodexHookArguments.swift Integrations/launch MisttyShared/Models/AgentHook.swift MisttyCLI/Commands/AgentCommand.swift README.md MisttyTests/Services/CodexHookTests.swift
git commit -m "Inject reviewed Codex hooks and verify the combined feature" -- MisttyShared/Models/CodexHookArguments.swift Integrations/launch MisttyShared/Models/AgentHook.swift MisttyCLI/Commands/AgentCommand.swift README.md MisttyTests/Services/CodexHookTests.swift
```

## Release checks for Task 10

- [ ] Use the logging convention above for `swift build`, `swift test`, `just bundle` and `just bundle-release` separately. Require exit 0 for each and zero XCTest failures. Review intentional snapshot changes individually.
- [ ] In both build/Mistty-dev.app and build/Mistty.app confirm executable bin entries, bundled CLI and plugin resources. Check PATH after login, aliases, explicit wrappers and independent toggles with new shells. Confirm neither harness’s global files changed.
- [ ] With two windows and a zoomed sibling, verify a generic notification while waiting, a completion between waiting rows and a minimized destination. Click a banner and use ⇧⌘J, ⌘J and the sidebar in turn. Confirm final keyboard focus, badge count, non-clearing siblings and stable cycling after removing the middle item.
- [ ] Hide the toolbar while work remains and repeat keyboard navigation. Check global counts after restoring it. Close, move and restore panes, then compare pane get/list against the UI. Record any real-harness checks blocked on user approval separately from passing automated checks.
