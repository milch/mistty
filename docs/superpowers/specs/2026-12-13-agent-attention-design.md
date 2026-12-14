# Agent status and attention

## Intent

Let someone running several agents see which ones need a response, review completed work once, and jump to the exact split from any Mistty window, even after dismissing a macOS banner.

We chose pane-owned state, a global Attention section above window-local Sessions, persistent waiting items, and a Done indicator that survives review until the agent starts another task or exits. Use existing OSC titles. Bundle individually configurable Claude Code and Codex wrappers at stable paths. Respect Codex hook approval.

The exact defaults, ordering, CLI names, filter syntax, and lifecycle mechanics below are proposed implementation choices.

## Approaches

- **Pane-owned state (selected).** Observable MisttyPane owns each live record. WindowsStore derives the list from open panes. Pane moves keep state and closing panes removes them naturally. Reads traverse the tree and views must observe all relevant windows.
- **Central registry.** Convenient ordering and future subscriptions, at the cost of synchronizing a second inventory of panes with moves and closures.
- **Pane status plus separate notification queue.** Supports message history, but duplicates lifecycle and acknowledgement work for a one-row-per-pane interface.

For integration we chose automatic wrappers scoped to Mistty. They require careful executable lookup. An explicit hook installer would edit shared configuration. Marketplace plugins would require separate installation and updates. A local plugin loaded by the Claude wrapper needs neither.

## State and attention

Use the main actor. Walk normal terminal panes across all windows, sessions and tabs, including hidden splits. Exclude temporary popup surfaces. Keep state in memory only, including when restoring a pane with its old ID. No prompt analysis or notification history.

Each pane holds optional agent identity and status, separate unread flags for agent events and OSC, the latest bounded OSC title/body, and an ordering value assigned when attention begins. Absence of an agent differs from idle. Generic notifications never infer or overwrite agent state.

| Event | Attention membership | Effect of focusing the pane |
| --- | --- | --- |
| Agent needs input | Always while blocked | Clear unread, keep waiting |
| Agent done | Until reviewed | Clear unread, keep Done in Sessions |
| Working or idle | No agent item | No change |
| OSC 9 or 777 | Until reviewed | Clear that pane’s OSC item |

Attention is the union of these reasons, one row per pane. Moving to working, idle or a new agent clears the previous agent reason only. Exit clears the agent record. Independent OSC unread survives. Repeated identical agent reports are idempotent. Replace repeated OSC messages without moving the row. Show waiting first within a row, then unread completion, then generic notification.

A pane counts as viewed only when Mistty is active, its owning terminal window is key, its session and tab are selected and that exact split has terminal focus. An already viewed event starts read. Waiting still appears immediately. Switching tabs, activating the app or raising a window acknowledges only the final focused split. Avoid transient acknowledgement of the previously selected split during a jump. Banner dismissal changes nothing.

Use NotificationService for OSC ingestion and existing banner policy. Preserve the notifications.enabled gate for OSC. Denied macOS banner permission must leave in-app state usable. Agent status works independently, with no additional hook-generated system banners in v1. Keep ordinary BEL separate with existing tab semantics. Derive tab highlights and Dock count from legacy bell or unread panes, counting each tab once. Recompute on state, focus and structural changes.

## Navigation and presentation

```text
ATTENTION                     2
  ◉ Fix session restoration   •
  ✓ Update flake            ↗ •

SESSIONS
  ▾ mistty
      Shell
    ◉ Fix session restoration
    ● Run benchmarks

1 waiting · 1 running · 1 completed      ⌘J Switch   ⇧⌘J Review
```

Use the compact mockup. Hide empty Attention. Use the emitting pane’s sanitized processTitle, falling back to the existing tab display title, with session and window context in help and accessibility text. Show ↗ for another window and a separate unread dot. Keep existing Sessions grouping, drag targets, tab names and selection. For tabs with multiple agents show one status by priority waiting, working, done, idle. Distinguish states with glyphs as well as color. The sketch shows the optional bottom toolbar.

Proposed default in config.toml

```toml
[ui]
show_attention_toolbar = true
```

When enabled, show the toolbar only while there are tracked agents or pending notifications. It counts all agent panes globally, including reviewed completions. When disabled, remove it from the layout in every window and return the space to the terminal. Apply changes on config reload. Sidebar indicators, ⌘J, ⇧⌘J and CLI state remain available in either mode. Adapt to narrow windows by dropping hints first. Render actual configured shortcuts.

Order rows oldest outstanding first using a monotonic sequence. The configurable next_attention action defaults to ⌘⇧J. Cycle in displayed order after the focused row, wrapping and skipping the current pane. If review removes the focused row, retain its sequence as a navigation cursor while focus stays there. Continue with the next higher sequence, wrapping at the end. With no row or cursor, start at the oldest. For A waiting, B done, C waiting, reviewing B from A must lead to C on the next press. If no other target exists, do nothing. Sidebar click, Review, banner click and picker selection share a focus operation. Resolve the live pane ID, hide any covering popup without terminating it, clear zoom if a different split is zoomed, select session and tab, raise or restore the owning window and focus the terminal. Ignore stale targets. Keep the current session in its window.

In ⌘J add a global Attention group with the same order and reasons, searchable by title, session, agent and latest OSC summary. Preserve normal session selection by default. Enter on an attention row focuses its pane. A leading `is:waiting` token restricts results to agents needing input and allows trailing fuzzy search. Suppress directory creation in that filter. Refresh while open and preserve selection by stable item ID. Dismissing the picker alone never reviews a row.

## CLI and launch integration

Extend existing pane get/list responses additively with agent, status, unread, needsAttention, and latest pending notification summary. Keep list scope and existing fields. Expose `mistty-cli pane status working|needs-input|done|idle` with an explicit pane option or inherited MISTTY_PANE_ID. Reject missing or stale targets, never guess the front pane. Hook adapters share this state transition path. Waiting for changes and reading the last N scrollback lines are follow-ups. Leave the existing viewport get-text behavior unchanged.

Alongside MISTTY_SOCKET export MISTTY_PANE_ID and MISTTY_BIN_DIR from TerminalSurfaceView using the actual running bundle. Package both development and release builds with executable wrappers at `Contents/Resources/bin/{claude,codex}` and use the bundled `Contents/MacOS/mistty-cli`. A script can invoke `"$MISTTY_BIN_DIR/codex"` directly. Support absolute per-invocation MISTTY_REAL_CODEX and MISTTY_REAL_CLAUDE overrides for custom installations.

Default [integrations] claude and codex to true. For new shells expose only enabled commands automatically through PATH, using per-enabled-command shim directories separate from the stable explicit paths. Explicit calls inside Mistty still opt in when automatic wrapping is off. Leave shell startup files and global agent settings alone. Check PATH after macOS login shell initialization. Document cases where aliases or later PATH edits take precedence.

Resolve the real command by skipping wrapper and shim file identities, guarding reentry and preserving the user's remaining search order. Forward original argument boundaries, streams, working directory, signals and exit status. Pass through outside Mistty, for utility commands and when hook preparation fails. If no executable exists, fail clearly with exit 127. Never retry an agent after launch. Keep ordinary interactive launches and resume supported. Headless automation, remote SSH injection and nested agent tracking are out of scope.

## Hook adapters and cleanup

- Claude Code loads a bundled plugin via --plugin-dir. Preserve caller --settings and user hooks.
- Codex adds session-scoped hook definitions via -c. Keep commands stable by reading pane and launch identifiers from the environment. Preserve unrelated hooks and skip conflicting injection if it would overwrite explicit caller definitions. Let users review new or changed definitions in /hooks. Never change approval settings. An unapproved integration leaves the agent usable.
- Hook commands use a private CLI adapter to map structured events. Consume only necessary event metadata. Ignore nested agents. Session start means idle, prompt submission means working, permission requests and explicit interactive prompts mean needs-input, resumed activity means working, normal turn stop means done, interruption means idle and session end clears state. A question in final prose is still done. Require verified start, working, completion, exit and permission wait/recovery flows for each supported harness version. Test approval, denial and interruption before enabling each wait trigger. If an optional interactive question lacks a reliable recovery event, omit that trigger and document the gap. Never infer answers from screen text.
- Bind reports to a live pane instance and unique launch generation. Register the wrapper process before exec and monitor its exit in Mistty, including abnormal termination. Reject late events after exit or replacement. Require an actual agent report before displaying status. Manual CLI reports without a launch identity belong to the foreground job and expire when that job ends. The builder chooses the process monitoring API and exact IPC representation.

The isolated spike verified Claude 2.1.346 plugin coexistence with explicit settings and Codex 0.177.4 app-server discovery alongside hooks.json. Codex reported a stable untrusted definition across two pane IDs. Verify actual interactive execution and approval persistence before promising one-time setup.

## Verification

Use XCTest for transitions, independent siblings, overlapping reasons, order and wrap, stale events, moves, closures, restoration, filtering, response compatibility and config defaults. Test wrappers with fake executables, duplicate PATH entries, explicit overrides, disabled integrations, existing settings, missing dependencies and quoted arguments. Verify toolbar config round trips, automatic hiding when empty, and disabling it during active work without losing keyboard navigation or reserving layout space. Test both bundle variants. Manually verify macOS focus, zoom, minimized windows, banner dismissal, Dock counts, picker focus and keyboard-only operation. Exercise real permission, completion, resume, cancellation and exit flows for both harnesses in isolated profiles. Record unsupported events explicitly. Keep Git worktree grouping and restoration of conversations separate.
