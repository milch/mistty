# Mistty daemon mode

December 19, 2026 · Design for review

## What survives

Quit Mistty halfway through an edit in Neovim. An agent in another tab finishes while the app is gone. Open Mistty again and the unsaved buffer is still there, the same shell jobs are running, and the agent's completion is unread in Attention. A CLI script can inspect or change those sessions the entire time.

The agreed design is a full session daemon, one attached GUI at a time, concurrent CLI clients and a native Ghostty remote I/O backend. The lifecycle, rollout and protocol choices below are proposals for review.

The guarantee covers GUI quit, crash, force quit and compatible app updates within one macOS login. A daemon failure, logout, reboot or lost SSH connection can end jobs. Existing command and conversation restoration remains useful for cold starts. Remote attachment, concurrent GUIs, daemon hot replacement and restoring RAM after a reboot are outside v1.

## P1 follow-up — Remote daemons from the session switcher

From the session switcher (⌘J), select a remote host to start `misttyd` there or reconnect to its existing daemon. Show the host alongside its sessions so users can switch between local and remote workspaces. The remote daemon owns the PTYs, panes, tabs and sessions. Closing Mistty or losing the network connection must leave those jobs running on the host.

Remote agents should have full feature parity with local agents, including CLI and hook integration, live status, needs-input and completion notifications, unread state, Attention ordering and jumping to the originating pane. Keep host and pane identities distinct when two machines use the same numeric IDs.

To verify parity, launch an agent on a remote host from ⌘J, disconnect, let the agent finish, then reconnect through ⌘J. The original workspace and scrollback should return, and Attention should take the user to the same remote pane with the completion still unread until viewed.

## Approaches

| Approach | Benefit | Cost |
| --- | --- | --- |
| **A. Native Ghostty remote backend, chosen** | Keep the Metal renderer, keyboard handling, selection, copy mode and search. Reconstruct a terminal from the daemon's live state. | A maintained Zig patch, a second parser for displayed panes and compatibility tests across releases. |
| B. Run an attachment helper in a local PTY per surface | A quick way to connect an unmodified surface. | Adds a process and PTY per view. Reconstructing scrollback, modes and terminal replies through an ordinary terminal stream is difficult. |
| C. Send cell updates to a new renderer | One terminal parser per pane. | Mistty would own text rendering, graphics, selection, input integration and accessibility. |

A daemon that merely holds PTY descriptors would still leave the workspace, CLI and agent hooks dependent on the GUI. The full daemon keeps these working while detached. Mistty retains its own session model and shortcuts without a tmux dependency.

## User actions

| Action | Result |
| --- | --- |
| Quit, crash or update the GUI | Drop its connection. Preserve windows, sessions, tabs, panes, popup processes, layouts, last selection and terminal sizes. |
| Reopen Mistty | Attach to the live workspace first. Show the selected panes immediately and subscribe to other screens as they become visible. |
| Close a pane, tab, session or window explicitly | Keep today's close semantics. Terminate the affected jobs, remove the subtree and retain the existing recently closed window behavior. Reopening a closed window starts fresh jobs. |
| Hide a popup or switch tabs | Release the display subscription as needed. Keep the job running. |
| A job exits while detached | Apply the same exit and wait-after-command policy as when attached. Track the exit once. A completed foreground command returning to its shell leaves the shell pane alive. |
| Start a second GUI | Activate the current GUI if possible. Otherwise report that it is already attached. Never steal its input connection. |
| End all sessions | Provide a confirmed **Quit and End All Sessions** and an explicit CLI stop operation. Show affected pane count and require explicit confirmation for a nonempty workspace. Clear automatic restore state on intentional shutdown. |

An explicit close is a command. Releasing an NSView, disconnecting a socket or unmounting a SwiftUI window never implies close. Intercept user window closure separately from app termination, including when macOS closes several windows during quit. An acknowledged close stays closed through reconnect.

## Process and data ownership

```text
Mistty.app  ── workspace commands, events and pane streams ──┐
mistty-cli  ── existing local request and reply protocol ────┤
                                                            ▼
                                                         misttyd
                                          logical windows → sessions
                                                   tabs → split trees
                                                pane → VT + PTY → job
```

- **misttyd** is a bundled Swift executable. It owns the workspace, all ID allocation, active markers, geometry, launch settings, popup lifetimes, attention and foreground job tracking. Each live pane has a PTY master, child lifecycle and headless terminal backed by libghostty-vt. It drains output even with zero subscribers. It creates no views or Metal resources.
- **Mistty.app** owns NSWindows, SwiftUI, fonts, rendering, shortcuts, clipboard prompts, notification presentation and local view state such as search, copy-mode cursor, viewport and selection. It observes a replica of the workspace and sends commands. A window can exist in the daemon without an NSWindow. Selection and scroll position may reset when a view is discarded.
- **MisttyShared** holds value types, wire contracts and shared validation. Extract pure workspace operations and launch rules from WindowsStore, WindowState, MisttySession, MisttyTab and MisttyPane into a headless module. Keep AppKit references, window registration and observation adapters in the GUI. Reuse PaneLayout and existing command semantics. Avoid maintaining separate GUI and CLI mutation paths.

Serialize structural mutations in the daemon. An initial workspace snapshot at revision R includes logical windows, layouts, active IDs, pane identities, dimensions, metadata and Attention. Subscribe atomically to events after R. Send ordered changes with revision and command ID. On a gap, replace the replica from a fresh snapshot. Reject stale targets and base revisions for conflicting layout edits. Never retry input or a destructive command blindly after a lost acknowledgement.

Each daemon boot has a unique epoch. Keep the existing numeric pane ID and **same** PaneIdentity.instance UUID for a live job across attachments. Recreating a job mints a new UUID, including cold restore and reopen. Scope GUI connections, subscriptions and input to the epoch and pane instance. Reject a late frame or an old agent hook targeting a replacement pane.

### Targeting a pane from scripts

Keep v1 CLI targeting semantics explicit. An unqualified numeric ID resolves at execution time and 0 means the active pane at that instant. It cannot prove which job a script observed in a previous daemon. Never carry pending requests across connections. Add optional epoch and instance fields to pane responses and input commands for clients that need a checked target. Validate both atomically before writing. Preserve existing v1 clients and test intentional ID reuse across cold restore.

## Launch, discovery and recovery

Proposed rollout is opt-in during development, with the current in-process mode available for rollback. Select one mode at startup per build variant. Never run two owners of a variant's socket. Enabling the feature takes effect at a clean launch. Existing GUI-owned jobs cannot be adopted in place. Disabling it with live daemon sessions requires ending those sessions explicitly or continuing to attach.

Bundle and sign misttyd alongside mistty-cli in dev and release apps. Use a per-user, on-demand launch independent of GUI lifetime. The first proof should launch a detached helper directly, with its own process session, closed inherited descriptors and redirected standard streams. Verify it survives an actual bundled app quit and force quit. Use a per-user launch agent if macOS app lifecycle management prevents this. No login-time service is needed.

1. Resolve the existing build-specific MisttyIPC socket location. Preserve MISTTY_SOCKET for CLI clients. Use a separate sibling socket for persistent GUI streams. The daemon holds an exclusive per-variant lock for its lifetime. All potential owners must honor it. Probe for a legacy listener before startup. Replace IPCListener's unconditional unlink with cleanup only under the lock after proving a stale endpoint.
2. Connect first. A GUI or explicit CLI start can launch a missing daemon. In daemon mode, replace IPCClient.ensureReachable’s implicit GUI launch with a connection check. Ordinary queries and hooks never create a workspace on a connection failure. Keep current launch behavior for non-daemon mode. Treat busy, timeout, permission and version errors distinctly from confirmed absence. Concurrent starters converge on one owner.
3. Negotiate the protocol before any mutation. Award one GUI connection the attachment. On disconnect revoke its input rights and release pending requests. A new GUI may attach once the old connection is gone. CLI clients remain independent.
4. A live owner always wins, including an empty workspace. Ignore AppDelegate's AppKit workspace data on this path. Never replay initial input, SSH, Claude or Codex resume commands into a live pane.
5. On first enable with a new daemon, import the existing AppKit workspace once if available, before creating default windows. Serialize this initialization with CLI startup. A first-ever explicit CLI start creates an empty logical workspace without reading AppKit state. A daemon initialized headlessly with its own workspace takes precedence.
6. If a nonempty daemon checkpoint exists after loss, bare `mistty-cli daemon start` exits with a recovery-required error and leaves it untouched. Require `--restore` to apply cold restore rules or `--fresh` to explicitly discard that checkpoint. Decide under the owner lock, before opening a writable workspace. No flag can replace a live owner.
7. Maintain a per-variant cold-restore checkpoint using the existing WorkspaceSnapshot schema and restore rules. Write atomically on structural changes and coalesce CWD, foreground and agent metadata updates. Persist explicit closes and an empty-workspace marker. Do not write terminal contents or raw input to disk.
8. After confirmed daemon loss, show the GUI that jobs were lost and offer cold restore or a fresh workspace. Never claim process continuity. A transient broken stream puts the GUI into a disconnected state with input disabled while it reconnects. Never echo buffered keystrokes into another job.

Use a mode flag readable by both CLI and GUI before connecting, with an active daemon taking precedence over a changed setting. Keep the existing owner-private socket directory and permissions. Check local peer identity on both endpoints, bound frame sizes and allocations, and reject malformed requests. Treat same-user CLI access as privileged terminal access. Never log terminal contents, clipboard payloads or input. Keep dev and release locks, sockets, checkpoints and build resources separate.

## Terminal ownership and the Ghostty patch

The pinned Ghostty revision is `83fb95624`. Its `src/termio/backend.zig` only implements exec. The standalone `include/ghostty/vt/snapshot.h` API restores a **headless terminal**. There is no corresponding surface adoption API in `include/ghostty.h`. Bridging these safely is the main feasibility question.

Build libghostty-vt for the daemon and patched GhosttyKit for the GUI from the same source and features. Extend the current patch workflow under `patches/ghostty/` and the worktree setup for both artifacts. Keep the public boundary small.

- Add a remote backend to the embedded surface creation path. Bypass subprocess launch, local PTY ownership, initial command injection and child shutdown. Freeing the surface only releases local resources and its subscription.
- Expose operations to initialize a remote surface from a snapshot, ingest ordered output and geometry, and return user input and size requests. Restore into the renderer's actual terminal and stream handler under its synchronization rules. Rebind references, callbacks, renderer state and the unfinished parser sequence before accepting new bytes. Never cast a standalone C terminal handle to a surface.
- Install headless VT callbacks for WRITE_PTY, BELL, TITLE_CHANGED, PWD_CHANGED, DESKTOP_NOTIFICATION and PROGRESS_REPORT. The daemon alone answers terminal queries, handles OSC events and records bells, CWD, title, progress and notifications. The GUI parser updates display state while suppressing duplicate replies and external effects at their source. Keep user keystrokes, IME, paste and mouse reports distinct from machine-generated replies before they enter Ghostty's shared write queue. Focus transitions follow one daemon-controlled path.
- Forward permission-sensitive clipboard requests once to the attached GUI using the current policy and verified foreground process. Bind each request to a pane instance and attachment. Deny on disconnect, timeout or absent GUI. Never replay stale clipboard operations on attach. Keep “Allow in This Session” scoped to the GUI attachment and Mistty session, clearing temporary grants on either disconnect or session close. Clear equivalent protocol grants in the daemon on detach. Keep persistent user rules unchanged.
- The pinned VT clipboard callbacks require an answer before returning. Wait only on a dedicated per-pane worker with a bounded timeout, outside shared locks and the socket reader. The control channel must still deliver the answer or cancel it. Route mode-dependent paste through the daemon to keep Kitty paste grants with the terminal that will handle the read.
- Compare headless VT callbacks against Ghostty's application stream handler. Fill missing behavior in a small native bridge where needed. Test device queries, OSC, graphics, keyboard modes and shell integration explicitly. Treat unsupported behavior as a compatibility issue before rollout.

### Job launch

Use a consistent per-user launch environment for both GUI and CLI starts. Construct a clean baseline from the user account, system executable paths, locale and per-user temp directory. Pass through only reviewed login-session values such as the SSH agent socket. Never capture a caller’s project environment, credentials or CWD as global defaults. Run shell startup and apply configured overrides for each job. Resolve bundle resources and shim paths afresh for new jobs. Test with a CLI launched from inside another pane carrying a sentinel secret and a modified PATH.

The daemon must reproduce Ghostty's launch behavior, including controlling TTY and process groups, login shell, CWD, terminfo, shell integration, overrides, shims, MISTTY_BIN_DIR, MISTTY_SHIM_PATH, MISTTY_SOCKET, MISTTY_PANE_ID and MISTTY_PANE_INSTANCE. Derive these from the actual variant and current pane, excluding stale inherited values.

Reuse Ghostty's subprocess logic where practical behind a narrow bridge. Observe foreground process groups on the real PTY. Reap exited children and release every descriptor. Execute each initial command exactly once at creation. CLI-created panes start even with no GUI, using the last known size or 80×24 until measured.

## Attaching a live pane

Workspace snapshots describe layout. Terminal snapshots describe the emulator at an exact point in its output. Neither contains a live process.

1. Serialize PTY reads, resizes and terminal-setting changes per pane. Assign each a sequence number. Keep parsing and replying independently of subscriber speed. Enable bounded continuation tracking (GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES) before the first byte. If an unfinished escape sequence exceeds the limit, defer the snapshot until tracking recovers. Keep servicing the PTY and report the delay.
2. On subscription capture a consistent snapshot at sequence S and register delivery from S+1 in the same serialized operation. Include pane instance, size in cells and pixels, configuration revision and subscription generation. For the first proof, encode to a bounded memory buffer before releasing the pane, with no network waits in the critical section. Measure pause time on large histories.
3. Transfer bounded chunks separately from CLI traffic. Start with full decode through FINISH for correctness. Then take advantage of Ghostty's READY marker to present the current screen first and load older history incrementally. Interleave live events only after validating the surface bridge supports that. Never replay historical OSC effects.
4. Apply output and accepted geometry in order, once each. The GUI proposes dimensions. The daemon orders the resize with output, updates its terminal and PTY, and publishes the accepted dimensions. Suppress independent speculative terminal reflow in the surface. Preserve the last size while detached. Reattaching at a new size starts from the old geometry and applies a real resize after the snapshot boundary.
5. Bound pending data per subscriber and across the connection. A gap, overflow or invalid snapshot invalidates that subscription. Drop its queued deltas, show reconnecting and resnapshot at a newer sequence. Ignore late chunks from older generations. Back off after repeated failures and surface a diagnostic. Ordinary output delivery must never block a job on the GUI. Only an active permission request may briefly pause that pane’s VT processing.

Keep a bounded scrollback budget per pane and limit simultaneous snapshot transfers. Measure daemon memory, time to first usable screen, live input latency and total memory with many hidden panes. The second parser and duplicated visible history are real costs of A.

## Headless control and Attention

Preserve current CLI paths and v1 request and reply compatibility. Move IPCService operations to the authoritative model. Use logical window IDs and the last active selection when detached. Require an explicit target if there is no selection. Focus changes update the logical selection for the next attachment. Window creation creates a logical window, rendered on attach. Split and resize use stored geometry.

Replace ghostty_surface_text and surface reads in CLI commands with daemon input and text access. Match existing text and newline semantics. Read the visible viewport when attached where available, and the live terminal grid when detached. Commands that genuinely need a GUI must return a clear error without launching one. Reload terminal policy in the daemon and relay UI config changes to the GUI.

Keep existing agent registration, launch validation and process-exit monitoring in the daemon. Validate pane instance and foreground group even when detached. Preserve unread order, completion and conversation IDs. The GUI reports actual focus using AttentionFocus, including key-window and first-responder checks. A review acknowledges only the attention sequence the GUI displayed. Clear focus on disconnect. No pane is considered viewed while detached. Deliver updated Attention state on attach without firing a backlog of macOS banners. The GUI presents new notifications while attached.

## Updates

Negotiate control protocol range and an explicit Ghostty codec compatibility identifier before accepting snapshots. Snapshot format v1 carries no binary compatibility guarantee. A matching format number alone is insufficient. Initially require a tested codec match and keep the codec pinned across ordinary releases.

A replacement GUI connects to the existing daemon. Leave the old daemon serving its jobs until drained. If a newer GUI attaches to a compatible older daemon, schedule replacement only once there are no remaining sessions and no attached GUI. On the next launch start the bundled helper. Test previous-release daemon to new GUI and CLI, including spawning a new pane after the bundle is replaced. For a codec change, ship a tested reader for the previous supported codec or hold that release until migration is resolved.

On incompatible versions leave the daemon, jobs and socket untouched. Explain which versions are involved and offer reconnect with a compatible build or explicit end-all with confirmation. Never silently restart a busy daemon or launch duplicate jobs from the checkpoint.

## First proof and release criteria

Start with one real pane and two processes in the isolated worktree. Prove the backend before moving the workspace model.

- Open Neovim with unsaved edits, record the shell and editor PIDs and TTY, kill the GUI, attach a fresh surface, verify the same processes and edits, resize and keep typing. Exit the editor and verify the original shell and scrollback.
- Repeat with a counter writing while detached. Compare the restored grid, cursor, modes and history against uninterrupted output. Cut snapshots halfway through UTF-8 and escape sequences. Interleave resizes and verify exactly one terminal reply per query.
- Exercise abrupt disconnect during snapshot, slow consumer, stale input, normal exit, explicit close and repeated attach cycles. Check process, descriptor and memory growth. Verify an incompatible GUI leaves the same job reachable from a compatible GUI.

If the bridge cannot restore a real surface or prevent duplicate replies, stop and revisit the backend before migrating models. A successful static screenshot alone is insufficient.

For the full feature, unit-test workspace revisions, ID reuse, startup races, restore precedence, lifecycle and Attention. Run integration tests with a temporary socket directory and real PTYs. Cover detached CLI mutations, two agents in one directory, a deleted pane, a newer daemon workspace than AppKit's checkpoint, and malformed frames. Manually verify bundled macOS quit and relaunch, multiple windows, popups, clipboard, input methods, copy mode, search, SSH, dev/release isolation and a compatible upgrade. Run the full Swift suite.

The builder can choose the Swift concurrency primitives, native bridge implementation, framing details, buffer budgets and performance thresholds based on measurements. Keep the first proof separate from default enablement.
