# Mistty daemon mode implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep every live pane and its terminal state running independently of the macOS frontend, with a working headless CLI.

**Architecture:** A bundled Swift daemon owns the workspace, PTYs and authoritative Ghostty VT terminals. The single GUI renders subscribed terminals through a patched GhosttyKit backend. A sequenced snapshot and output stream reconnects a new GUI to the same jobs.

**Tech Stack:** macOS 14+, Swift 6, SwiftPM, AppKit, SwiftUI, Darwin PTYs, Unix sockets, Ghostty 1.4.0, Zig, XCTest, Nix and just.

**Spec:** [Approved daemon design](../specs/2026-12-19-daemon-mode-design.md) at `d16f970`. Read it before starting. The tasks below form one dependency chain. Each phase ends in a runnable checkpoint.

## Global Constraints

- Start from the isolated `daemon-mode` branch. Keep `PLAN.md`, main checkout artifacts and the Ghostty gitlink untouched. Commit Mistty patch files, never submodule edits.
- Pin both native libraries to `83fb95624` with matching terminal features. Keep the GUI and daemon in separate link products. No GUI dependencies in the daemon.
- One GUI per build variant, concurrent CLI clients, local user only. Opt in at startup. Keep existing non-daemon behavior.
- Only explicit close or end-all terminates jobs. No automatic command replay on reconnect, blind input retries, automatic recovery after daemon loss or replacement of a busy daemon.
- Keep dev and release socket paths, locks, checkpoints and resources separate. Preserve CLI v1. Never persist terminal bytes or log input, output or clipboard data.
- Use private temporary directories and fixture jobs for tests. Never target the user's running app or real sockets. Pipe long commands to logs, check exit status and grep failures and test totals.

## Review Focus

- A reconnect in the middle of a UTF-8 character or OSC must complete it once, even across a resize (2, 5, 7).
- A full writer queue for a hidden or stalled client must leave the PTY and unrelated panes responsive (5, 13).
- A replacement pane with a reused number must reject stale GUI input, checked CLI writes and old agent hooks (9, 11, 12).
- A permission prompt interrupted by GUI death must deny once and unblock the requesting pane (13).
- Racing launches and an incompatible update must leave the original daemon reachable with its jobs intact (4, 15, 18).

---

## File and test conventions

| Location | Responsibility |
| --- | --- |
| `MisttyShared/Daemon/` | Wire values, identity checks, launch selection and pure policy shared by app, CLI and daemon |
| `MisttyDaemonCore/`, `MisttyDaemon/` | Terminal workers, authoritative workspace, command service and the executable entry point |
| `Mistty/Daemon/` | Socket client, observable replica, Ghostty surface adapter and AppKit coordination |
| `MisttyTests/Daemon/` | Pure Swift tests and subprocess fixtures. Exercise the VT library through the daemon executable so the GUI test bundle never links both Ghostty builds |
| `patches/ghostty/` | Changes to the embedded backend and snapshot adoption in the pinned source |
| `Tests/Daemon/` | Local two-process acceptance harness, fixtures and release checks |

Each task lists repository-relative paths. Braces expand to filenames and a directory applies to every name within its braces. Swift test filters below name XCTest classes in `MisttyTests/Daemon/<Class>.swift` unless another path is given. For test runs that invoke the child directly, rebuild with `mistty_check swift build --product misttyd` before each run. The assertions are the contract to put inside each named test. Bind fixture values locally. Commit only listed changes, including the named test.

Run each Swift test command from the worktree with this log wrapper. On the first run check that the failure concerns the new contract. A missing unrelated dependency is a setup error. A green run requires exit zero, a nonzero count of matching tests and zero failures.

```bash
mistty_check() {
  local log result
  log=$(mktemp -t mistty-daemon) || return 1
  "$@" >"$log" 2>&1
  result=$?
  grep -E 'error:|failed|Executed .* tests|Test run with|PASS|Build complete' "$log" | tail -25
  printf 'Full log %s\n' "$log"
  return "$result"
}
```

Use the initial limits below as testable starting values. Tune them only after recording measurements in phase IV.

## Phase I — One real terminal, two processes

Keep this proof behind a debug-only launch argument. The app's normal launch, sockets and saved state stay unchanged through task 8. A small harness launches the built daemon and exercises its private protocol. Use fixtures in a short, unique directory under /tmp so sockaddr_un fits.

### Task 1 — Isolate the native build and prove VT linkage

**Files** `justfile`, `Package.swift`, `MisttyDaemon/Main.swift`, `MisttyDaemonCore/VTVersion.swift`, `Tests/Daemon/build-check.sh`, `.github/workflows/ci.yml`

**Interface** Consume the existing `just patch-ghostty` and `just setup-worktree`. Produce `just build-daemon-libs`, executable product `misttyd` and debug `misttyd --check-vt`.

- [ ] Write the testPrivateBuild fixture in `Tests/Daemon/build-check.sh` with these assertions.

```bash
test ! -L vendor/ghostty/macos/GhosttyKit.xcframework && \
  test ! -L vendor/ghostty/zig-out/share && \
  test -d vendor/ghostty/zig-out/lib/ghostty-vt.xcframework && \
  test "$(.build/debug/misttyd --check-vt)" = VT_OK
```

- [ ] Run `mistty_check bash Tests/Daemon/build-check.sh`. Expect shared outputs to fail isolation.
- [ ] Before either Zig build, record target hashes and detach only links verified to target main’s generated framework and share directory.
- [ ] Refuse unknown links. Never delete their targets.
- [ ] Keep setup-worktree idempotent for local outputs, including VT. A shared VT link must also be detached before rebuilding. If no compatible VT framework is available, build the local pair. Have build-daemon-libs run the existing patched native build and a second `zig build -Demit-lib-vt=true -Demit-xcframework=true -Doptimize=ReleaseFast` inside the submodule in the Nix shell.
- [ ] Create MisttyDaemonCore and MisttyDaemon targets and a misttyd product.
- [ ] Wire the `GhosttyVt` module to the daemon only. Make the check allocate and free an 80×24 terminal. Update CI and release prerequisites to produce both artifacts before SwiftPM loads the manifest.
- [ ] Ensure subsequent just bundle-release builds select the same patch series.
- [ ] Run `mistty_check just build-daemon-libs && mistty_check swift build --product misttyd && mistty_check bash Tests/Daemon/build-check.sh`. Print PASS after the shell assertions.
- [ ] Verify main’s link targets and checksums are unchanged.
- [ ] Commit `build isolated Ghostty libraries and a headless VT smoke test`.

### Task 2 — Round-trip the headless terminal

**Files** `MisttyDaemonCore/HeadlessTerminal.swift`, `MisttyShared/Daemon/GridSize.swift`, `MisttyDaemon/Probe.swift`, `MisttyDaemon/Main.swift`, `MisttyTests/Daemon/DaemonFixture.swift`, `Package.swift`, `MisttyShared/Models/PaneIdentity.swift`

**Interface** Create `GridSize(columns: UInt16, rows: UInt16, pixelWidth: UInt32, pixelHeight: UInt32)`. `HeadlessTerminal.init(size: GridSize) throws`, `feed(_ bytes: Data)`, `snapshot() throws -> Data`, `resize(_ size: GridSize) throws`, `text() throws -> String`. Tests invoke a debug-only `--probe` child with framed stdin/stdout. Set `PaneIdentity` Codable in `MisttyShared/Models/PaneIdentity.swift` before task 5.

- [ ] Write `MisttyTests/Daemon/VTProbeTests.swift` with these assertions.

```swift
func testContinuationAndReply() throws {
  XCTAssertEqual(restored.text, "A界B")
  XCTAssertEqual(restored.titleEvents, ["ready"])
  XCTAssertEqual(restored.replies, ["\u{1b}[1;5R"])
}
```

- [ ] Run `mistty_check swift test --filter VTProbeTests`. Confirm the missing behavior fails testContinuationAndReply.
- [ ] Set continuation tracking before the first write. Use a 65 MiB maximum consistent with the pinned decoder and a configurable smaller test limit. Encode via the VT snapshot writer, decode through FINISH and validate before publishing.
- [ ] Split the UTF-8 character after byte one, then split OSC 2 before its terminator in a separate round trip. Finish with CSI 6 n. Queue callback effects without reentering VT.
- [ ] Verify an over-limit continuation defers the snapshot until tracking recovers.
- [ ] Add a child-process fixture that fails on nonzero exit or timeout and closes all pipes.
- [ ] Keep the fixture independent of CLI auto-launch.
- [ ] Use the built binary at `$(swift build --show-bin-path)/misttyd`.
- [ ] Run `mistty_check swift test --filter VTProbeTests`. Require a green run.
- [ ] Commit `prove headless VT continuation and single query replies`.

### Task 3 — Give the daemon a controlling PTY

**Files** `Package.swift`, `MisttyPTY/include/MisttyPTY.h`, `MisttyPTY/Spawn.c`, `MisttyDaemonCore/{PTYJob,PaneWorker}.swift`, `MisttyDaemon/Probe.swift`

**Interface** Consume `HeadlessTerminal`. Produce `PTYJob.spawn(argv: [String], cwd: URL, env: [String:String], size: GridSize) throws -> PTYJob`, `foregroundGroup() -> pid_t`, `write(_ data: Data) throws`, `resize(_ size: GridSize) throws`, `close()`. `PaneWorker` serializes a job and terminal.

- [ ] Write `MisttyTests/Daemon/PTYJobTests.swift` with these assertions.

```swift
func testControllingTTYAndExit() throws {
  XCTAssertEqual(job.foregroundGroup, job.shellPID)
  XCTAssertEqual(afterResize.stty, "32 100")
  XCTAssertEqual(job.exitEvents, [17])
  XCTAssertEqual(job.openMastersAfterClose, 0)
}
```

- [ ] Run `mistty_check swift test --filter PTYJobTests`. Confirm the missing behavior fails testControllingTTYAndExit.
- [ ] Use a native forkpty/exec shim with arguments prepared before fork, a close-on-exec error pipe and only async-signal-safe child operations. Own and reap the child once. Use nonblocking reads and handle short writes, EOF and hangup. Drain final bytes before reporting exit. Have a real shell report its TTY and size, run a foreground child, return to the same shell, then exit 17.
- [ ] Verify the foreground group follows the child. Include failed exec, repeated close and a writer larger than the PTY buffer without any subscriber.
- [ ] Run `mistty_check swift test --filter PTYJobTests`. Require a green run.
- [ ] Commit `own a controlling terminal and drain detached output`.

### Task 4 — Claim a private endpoint and negotiate one attachment

**Files** `MisttyShared/Daemon/{DaemonPaths,Handshake,SocketOwner}.swift`, `MisttyShared/UnixSocket.swift`, `MisttyDaemonCore/AttachmentServer.swift`, `MisttyDaemon/Main.swift`

**Interface** Use `UnixSocket.sendFrame(fd:payload:)` and `receiveFrame(fd:maxSize:)`. Produce `SocketOwner.acquire(paths: DaemonPaths) throws -> SocketOwner`, `Handshake.negotiate(_ hello: Hello) throws -> Welcome`. Hello carries role (probe or GUI), protocol range and codec. Welcome carries epoch UUID, optional attachment UUID, selected protocol and codec. A probe never claims a slot. Define `DaemonPaths` for CLI and GUI endpoints, lock and recovery file. Use a debug-only fixture root injected on launch.

- [ ] Write `MisttyTests/Daemon/DaemonHandshakeTests.swift` with these assertions.

```swift
func testRaceAndIncompatiblePeers() throws {
  XCTAssertEqual(winners.count, 1)
  XCTAssertEqual(secondGUI.error, .busy)
  XCTAssertEqual(wrongCodec.error, .incompatible)
  XCTAssertEqual(reconnected.epoch, first.epoch)
}
```

- [ ] Run `mistty_check swift test --filter DaemonHandshakeTests`. Confirm the missing behavior fails testRaceAndIncompatiblePeers.
- [ ] Use a lifetime exclusive nonblocking file lock and probe both CLI and GUI endpoints. Only remove a demonstrably stale socket under lock.
- [ ] Refuse ambiguous errors, files, symlinks and unsafe directory ownership.
- [ ] Enforce 0700 directory, 0600 sockets and same-UID peers on both sides. Use protocol 1 and a codec ID covering Ghostty revision, patch and feature set. Validate limits before allocation, handle truncated frames and ignore failed handshakes for slot assignment.
- [ ] Start two fixture daemons concurrently.
- [ ] Reject malformed peers and a legacy live listener. On EOF revoke that connection’s rights before allowing a new GUI.
- [ ] Run `mistty_check swift test --filter DaemonHandshakeTests`. Require a green run.
- [ ] Commit `negotiate a single GUI and protect socket ownership`.

### Task 5 — Order snapshots, output and resizes

**Files** `MisttyShared/Daemon/PaneStream.swift`, `MisttyDaemonCore/{PaneWorker,PaneSubscription,AttachmentServer}.swift`, `MisttyDaemon/Main.swift`

**Interface** Use `PaneIdentity` and `GridSize`. Define `PaneCursor(epoch: UUID, pane: PaneIdentity, generation: UUID, sequence: UInt64)`. `PaneWorker.subscribe(generation: UUID) throws -> SnapshotCut`, `apply(_ event: PaneEvent) throws`, `PaneSubscription.nextFrame() -> Data?`. SnapshotCut holds cursor, size, config revision and snapshot bytes. `PaneEvent` carries output bytes, geometry or policy. `PaneFrame` carries cursor, snapshot header/chunk/end, live event or resync.

- [ ] Write `MisttyTests/Daemon/PaneStreamTests.swift` with these assertions.

```swift
func testCutDuringResizeAndOverflow() throws {
  XCTAssertEqual(events.map(\.sequence), [s+1, s+2])
  XCTAssertEqual(replica.grid, reference.grid)
  XCTAssertTrue(slow.requiresResync)
  XCTAssertGreaterThan(otherPane.bytesRead, 0)
}
```

- [ ] Run `mistty_check swift test --filter PaneStreamTests`. Confirm the missing behavior fails testCutDuringResizeAndOverflow.
- [ ] Expose debug `misttyd --proof-root <dir> -- <argv…>` for a single job. Publish its pane identity after the handshake.
- [ ] Handle user bytes and resize proposals only for the current subscribed generation. Emit a single PTY response through WRITE_PTY.
- [ ] Capture state at S and register delivery from S+1 on the same worker. Sequence VT writes, accepted sizes and terminal policy changes.
- [ ] Send a length-prefixed envelope with typed metadata and binary chunks up to 256 KiB.
- [ ] Keep network writes off the worker.
- [ ] Start with one 128 MiB snapshot in flight and 4 MiB queued live data per pane, 16 MiB per connection. Invalidate overflowed generations and signal resync over a reserved control queue.
- [ ] Reject oversized snapshots with a visible error.
- [ ] Test tiny injected limits, a split sequence crossing a resize, corrupt/truncated data and late frames.
- [ ] Send each bootstrap snapshot from immutable memory, releasing it promptly on failure.
- [ ] Reject input before readiness or with wrong epoch, attachment, generation or instance.
- [ ] Run `mistty_check swift test --filter PaneStreamTests`. Require a green run.
- [ ] Commit `stream bounded pane snapshots and ordered live updates`.

### Task 6 — Add a native remote surface

**Files** `patches/ghostty/0008-remote-backend.patch`, `Mistty/Daemon/RemoteSurface.swift`, `Tests/Daemon/remote-surface.sh`, `Tests/Daemon/SurfaceProbe.swift`

**Interface** Patch existing `include/ghostty.h`, `src/apprt/embedded.zig`, `src/Surface.zig`, `src/termio/{backend,Termio,Thread,stream_handler,message}.zig` in vendor/ghostty. Expose `ghostty_surface_new_remote(app, config, snapshot, len, callbacks)` returning nullable `ghostty_surface_t`, plus `ghostty_surface_remote_feed(surface, bytes, len)` and `ghostty_surface_remote_resize(surface, size)` returning bool. The callback table carries context, user writes and geometry proposals.

- [ ] Write the testRemoteSurface fixture in `Tests/Daemon/remote-surface.sh` with these assertions.

```bash
test "$spawn_count" = 0 && \
  test "$user_writes" = 1 && \
  test "$automatic_replies" = 0 && \
  test "$geometry_requests" = 1
```

- [ ] Run `mistty_check bash Tests/Daemon/remote-surface.sh`. Expect missing remote symbols.
- [ ] Record the patched baseline tree with a temporary Git index inside the worktree’s submodule before editing. Use that tree as the diff base for 0008. Never change the real submodule index.
- [ ] Add a remote branch before Exec initialization. Implement the Swift wrapper with callback lifetime tied to surface teardown.
- [ ] Use the pinned snapshot decoder’s `toOwned()` into final terminal storage before creating a persistent stream. Restore continuation once, reconnect renderer state and respect its mutex. Feed live bytes via Termio.processOutput. Suppress generated replies, focus reports, OSC effects and speculative terminal resize at their origins.
- [ ] Preserve user input before the common write queue. Freeing a remote surface must release only local state. In the script compile Tests/Daemon/SurfaceProbe.swift using an offscreen NSView against the local framework, feed a task 2 snapshot, type one key, request geometry and inject CSI 6 n.
- [ ] Exercise malformed snapshots and teardown.
- [ ] Keep added Zig definitions in tracked files so patch-ghostty’s scratch index can verify the series.
- [ ] Generate patch 0008 relative to the recorded baseline before the recipe checks the patch series.
- [ ] Run `mistty_check just build-daemon-libs && mistty_check bash Tests/Daemon/remote-surface.sh && mistty_check swift build`. Require PASS.
- [ ] Verify `just patch-ghostty` is idempotent.
- [ ] Commit `add the Ghostty remote surface backend`.

### Task 7 — Reconnect an AppKit view to the proof daemon

**Files** `Mistty/Daemon/{DaemonClient,RemoteSurface,ProofWindow}.swift`, `Mistty/App/MisttyApp.swift`, `Mistty/Views/Terminal/TerminalSurfaceView.swift`

**Interface** Consume tasks 4–6. `DaemonClient.attach(paths: DaemonPaths) async throws -> Welcome`, `subscribe(_ pane: PaneIdentity) async throws -> AsyncThrowingStream<PaneFrame, Error>`, `RemoteSurface.accept(_ frame: PaneFrame) throws`, `disconnect()`. `RemoteSurface` is main-actor isolated. Take the socket reader off the main actor.

- [ ] Write `MisttyTests/Daemon/RemoteSurfaceTests.swift` with these assertions.

```swift
func testLossDuringSnapshot() throws {
  XCTAssertFalse(view.inputEnabledWhileRestoring)
  XCTAssertEqual(view.appliedSequences, [41, 42])
  XCTAssertEqual(client.resubscriptions, 1)
  XCTAssertEqual(client.replayedInput.count, 0)
}
```

- [ ] Run `mistty_check swift test --filter RemoteSurfaceTests`. Confirm the missing behavior fails testLossDuringSnapshot.
- [ ] Use a fake surface sink for ordering tests. Use a nonblocking socket writer and acknowledge the snapshot before enabling input. Gate a debug `--daemon-proof <dir>` window before normal app startup and IPC registration. Mount a real surface only after a validated snapshot.
- [ ] Reject old generations, wrong identities and gaps. On disconnect discard unsent input and clipboard work, show reconnecting and retry with bounded exponential backoff. Forward sizing proposals to the worker and wait for ordered geometry.
- [ ] Test a reconnect at a different size, a partial snapshot and stale frames before enabling input.
- [ ] Run `mistty_check swift test --filter RemoteSurfaceTests`. Require a green run.
- [ ] Commit `attach a native Mistty view without starting a child`.

### Task 8 — Prove process continuity before migration

**Files** `Tests/Daemon/{continuity.sh,counter.py}`, `justfile`, `Mistty/Daemon/ProofWindow.swift`, `MisttyDaemon/Probe.swift`

**Interface** Use the private proof arguments above. Provide `just daemon-proof` with a private fixture root, unique bundle identifier and PID-scoped cleanup. Require local `nvim` and a graphical login.

- [ ] Write the testReattachAfterForcedQuit fixture in `Tests/Daemon/continuity.sh` with these assertions.

```bash
test "$before_pid:$before_tty" = "$after_pid:$after_tty" && \
  test "$missing" = 0 && \
  test "$duplicates" = 0 && \
  test "$replies" = 1
```

- [ ] Run `mistty_check bash Tests/Daemon/continuity.sh --negative-control`. Require the negative control to detect the broken invariant.
- [ ] Run once with a numbered writer and once with Neovim in the original shell. Create a private copy of the development bundle, change its identifier and sign it again.
- [ ] Verify the harness detects a deliberately missing counter value before trusting it.
- [ ] Record shell and editor PID, start time and TTY.
- [ ] Create an unsaved edit, quit the GUI, relaunch, force-quit only the fixture GUI and relaunch again. Inspect the recovered edit, alternate screen, resize, type, exit Neovim and scroll the original shell.
- [ ] Compare the finite counter grid and history to a continuously parsed reference. Repeat twenty attachment cycles and check descriptors and children return to baseline.
- [ ] Run `mistty_check just bundle && mistty_check just daemon-proof`. Expect the injected gap to fail, then PASS plus the manual observations. Stop here if process identity, redraw, live input or exactly-once replies fail. Resolve the backend before phase II.
- [ ] Commit `exercise native reattachment across GUI termination`.

## Phase II — A usable headless workspace

Keep the fixture daemon isolated while replacing the proof's one hard-coded job with normal session creation. Use the same workspace service for CLI requests and eventual GUI commands.

### Task 9 — Make the workspace authoritative

**Files** `MisttyShared/Daemon/{WorkspaceState,WorkspaceCommand,SplitTree}.swift`, `MisttyDaemonCore/WorkspaceService.swift`, `Mistty/Models/{PaneLayout,SplitDirection}.swift`, `MisttyShared/Models/PaneIdentity.swift`

**Interface** Extract ID-based operations from PaneLayout. Define Codable workspace state, `WorkspaceRequest(id: UUID, baseRevision: UInt64, command: WorkspaceCommand)` and `WorkspaceChange(revision: UInt64, commandID: UUID?, state: WorkspaceState)`. `WorkspaceService.execute(_ request: WorkspaceRequest) throws -> WorkspaceChange` and `subscribe() -> AsyncStream<WorkspaceChange>` are actor-isolated.

- [ ] Write `MisttyTests/Daemon/WorkspaceServiceTests.swift` with these assertions.

```swift
func testSplitMoveCloseAndReopen() throws {
  XCTAssertEqual(revisions, [0, 1, 2, 3])
  XCTAssertEqual(afterMove.instance, original.instance)
  XCTAssertNotEqual(reopened.instance, original.instance)
  XCTAssertThrowsError(try model.execute(staleSplit))
}
```

- [ ] Run `mistty_check swift test --filter WorkspaceServiceTests`. Confirm the missing behavior fails testSplitMoveCloseAndReopen.
- [ ] Port the existing window, session, tab, layout, popup and active-selection operations to ID-based values. Reuse split math in the GUI. Allocate IDs centrally.
- [ ] Preserve identity on moves and mint a new instance on recreation. Serialize commands and subscribe atomically with an initial state. Give the initial revision and daemon-generated events a nil command ID. Begin with complete state for each structural revision, excluding terminal bytes.
- [ ] Reject conflicting revisions and wrong identities. Retain the existing ten-entry nonempty closed-window stack.
- [ ] Check rename, reparent, navigation, zoom, popup visibility and split ratios against existing model tests.
- [ ] Run `mistty_check swift test --filter WorkspaceServiceTests`. Require a green run.
- [ ] Commit `centralize logical workspace mutations and revisions`.

### Task 10 — Connect pane lifetimes and launch settings

**Files** `MisttyDaemonCore/{PaneRegistry,JobLauncher,WorkspaceService}.swift`, `MisttyShared/Daemon/LaunchSettings.swift`, `Mistty/Config/MisttyConfig.swift`, `Mistty/Views/Terminal/TerminalSurfaceView.swift`, `Mistty/Models/PopupDefinition.swift`, `MisttyShared/Daemon/LaunchRequest.swift`

**Interface** Consume `WorkspaceRequest` and `PTYJob.spawn`. `JobLauncher.prepare(_ request: LaunchRequest) throws -> LaunchSettings` returns argv, cwd, environment, initial bytes, size and exit policy. `PaneRegistry.start(_ pane: PaneIdentity, settings: LaunchSettings) throws`, `close(_ pane: PaneIdentity)`. `LaunchRequest` includes pane, directory, command, initial-input mode, wait policy, bundle URL and optional last size.

- [ ] Write `MisttyTests/Daemon/PaneRegistryTests.swift` with these assertions.

```swift
func testLifecycleAndLaunchIsolation() throws {
  XCTAssertEqual(initialInputCount, 1)
  XCTAssertEqual(initialCells, [80, 24])
  XCTAssertNil(env["PROJECT_SENTINEL"])
  XCTAssertEqual(env["MISTTY_PANE_INSTANCE"], pane.instance.uuidString)
  XCTAssertEqual(exitsAfterDoubleClose, 1)
}
```

- [ ] Run `mistty_check swift test --filter PaneRegistryTests`. Confirm the missing behavior fails testLifecycleAndLaunchIsolation.
- [ ] Extract GUI-free launch configuration and shim-path rules. Construct a clean account-based environment for both launch paths, including locale, reviewed SSH socket, user temp directory and fresh bundle resources. Match Ghostty’s login shell, terminfo, integration scripts and overrides.
- [ ] Resolve current bundle paths at every spawn.
- [ ] Preserve MISTTY_SOCKET, MISTTY_BIN_DIR, MISTTY_SHIM_PATH and pane variables.
- [ ] Use the last geometry or 80×24.
- [ ] Test initial command versus shell input, SSH exec, popup wrapping, CWD, failed spawn rollback and wait-after-command.
- [ ] Start jobs before publishing successful creation. An exit must match its original instance. Closing subtrees releases their workers once, hiding or detaching releases none.
- [ ] Run `mistty_check swift test --filter PaneRegistryTests`. Require a green run.
- [ ] Commit `bind workspace pane lifetimes to daemon jobs`.

### Task 11 — Move the CLI onto the same command path

**Files** `MisttyShared/Daemon/CLIRequest.swift`, `MisttyShared/Models/PaneResponse.swift`, `Mistty/Services/{IPCService,IPCListener}.swift`, `MisttyDaemonCore/{CLIService,AttachmentServer}.swift`, `MisttyCLI/Commands/PaneCommand.swift`, `MisttyDaemon/Main.swift`

**Interface** Extract existing IPCListener request decoding and response framing. `CLIService.handle(_ request: CLIRequest) async throws -> Data` uses `WorkspaceService` and `PaneRegistry`. Add optional epoch and instance UUIDs to PaneResponse and sendKeys/runCommand parameters.

- [ ] Write `MisttyTests/Daemon/HeadlessCLITests.swift` with these assertions.

```swift
func testV1AndCheckedWrites() throws {
  XCTAssertEqual(legacyTarget, replacement.id)
  XCTAssertEqual(checkedWrite.error, .invalidArgument)
  XCTAssertEqual(replacement.received, "legacy\n")
  XCTAssertTrue(grid.contains("sentinel"))
}
```

- [ ] Run `mistty_check swift test --filter HeadlessCLITests`. Confirm the missing behavior fails testV1AndCheckedWrites.
- [ ] Preserve the one-request protocol, status bytes, v0 errors, v1 WireError and 16 MiB limit.
- [ ] Map create, read, update and delete, navigation, popup, state snapshot, version, reload and text operations to logical state. Use explicit window or last active selection, rejecting a missing target.
- [ ] Keep ID 0 semantics.
- [ ] Expose `--epoch` and `--instance` on both writing commands.
- [ ] Require both checked fields together and validate before writing. CLI text input is literal UTF-8, runCommand adds one newline. Read the live grid headlessly.
- [ ] Use the fixture CLI socket override and prestarted daemon.
- [ ] Defer agent events to task 12 and GUI reload delivery to task 17.
- [ ] Test actual CLI calls without a GUI, including switching a window, creating a split, inspecting text, reusing an ID and rejecting a stale epoch. Return explicit errors for GUI-only operations.
- [ ] Run `mistty_check swift test --filter HeadlessCLITests`. Require a green run.
- [ ] Commit `serve the existing CLI from the headless workspace`.

### Task 12 — Preserve agent identity and unread events

**Files** `Mistty/Services/{AgentLaunch,AttentionFocus,NotificationService}.swift`, `Mistty/Models/{PaneAttention,WindowsStore+Attention,MisttyPane}.swift`, `Mistty/Support/ForegroundProcess.swift`, `MisttyShared/Daemon/{AgentLaunch,PaneAttention,ForegroundProbe}.swift`, `MisttyDaemonCore/{AgentMonitor,CLIService,HeadlessTerminal}.swift`

**Interface** Share `AgentLaunch.accepts(_:generation:)`, `PaneAttention.apply(_:viewed:sequence:)` and the foreground probe logic. `AgentMonitor.record(_ event: AttentionEvent, pane: PaneIdentity)` and `review(_ pane: PaneIdentity, through sequence: UInt64)` publish workspace revisions.

- [ ] Write `MisttyTests/Daemon/DetachedAttentionTests.swift` with these assertions.

```swift
func testTwoAgentsAndLateReview() throws {
  XCTAssertEqual(first.status, .done)
  XCTAssertTrue(first.unread)
  XCTAssertTrue(second.unread)
  XCTAssertFalse(oldLaunchAccepted)
  XCTAssertEqual(bannersOnAttach, 0)
}
```

- [ ] Run `mistty_check swift test --filter DetachedAttentionTests`. Confirm the missing behavior fails testTwoAgentsAndLateReview.
- [ ] Reuse foreground group and process-start validation against the real PTY. Connect BELL, TITLE_CHANGED, PWD_CHANGED, DESKTOP_NOTIFICATION and PROGRESS_REPORT callbacks.
- [ ] Move hook registration, manual status, conversation binding, exit observation and OSC effects into the daemon. Two agents in one repository must retain distinct IDs. Drop focus when the GUI detaches.
- [ ] Apply review only to the displayed sequence, never clear a newer event.
- [ ] Preserve OSC notifications on agent exit. Mark only live events as eligible for banners.
- [ ] Wire real UI focus in task 17.
- [ ] Exercise stale PID, reused ID, out-of-order review and a detached completion followed by reattach.
- [ ] Run `mistty_check swift test --filter DetachedAttentionTests`. Require a green run.
- [ ] Commit `retain agent status and attention across detach`.

### Task 13 — Mediate clipboard and terminal side effects

**Files** `MisttyDaemonCore/{ClipboardBroker,HeadlessTerminal,AttachmentServer}.swift`, `MisttyShared/Daemon/ClipboardRequest.swift`, `Mistty/Services/ClipboardPermissionCoordinator.swift`, `Mistty/Daemon/DaemonClient.swift`, `Mistty/App/GhosttyApp.swift`

**Interface** Use the existing ClipboardPermission decision policy. `ClipboardBroker.resolve(_ request: ClipboardRequest, deadline: ContinuousClock.Instant) -> ClipboardDecision` is synchronous on the requesting worker. `cancel(attachment: UUID)` releases pending waits. Include request ID, attachment, pane identity and verified process in each decision. Declare `ClipboardDecision` as deny or allow with copied payload and the existing persistence choice.

- [ ] Write `MisttyTests/Daemon/ClipboardBrokerTests.swift` with these assertions.

```swift
func testDisconnectWhilePrompted() throws {
  XCTAssertEqual(decisions, [.deny])
  XCTAssertEqual(otherPane.completedQueries, 1)
  XCTAssertFalse(lateReplyAccepted)
  XCTAssertFalse(temporaryGrantSurvived)
}
```

- [ ] Run `mistty_check swift test --filter ClipboardBrokerTests`. Confirm the missing behavior fails testDisconnectWhilePrompted.
- [ ] Handle OSC 52 and 5522 callbacks on dedicated workers. Copy borrowed data, wait without shared locks, reply before callback return and deny on timeout, lost attachment or changed job. Use an independent control reader. Clear temporary and protocol grants on session close or detach, preserve configured rules.
- [ ] Route mode-dependent paste through VT. Deduplicate focus, title, bell, progress, size and query effects.
- [ ] Test timeout with an injected clock, absent GUI, queued input, permission changes and a concurrent second PTY.
- [ ] Run `mistty_check swift test --filter ClipboardBrokerTests`. Require a green run.
- [ ] Commit `isolate clipboard decisions and suppress duplicate effects`.

### Task 14 — Checkpoint cold recovery independently of live state

**Files** `MisttyDaemonCore/{CheckpointStore,WorkspaceService}.swift`, `MisttyShared/Daemon/Recovery.swift`, `MisttyShared/Snapshot/{WorkspaceSnapshot,RestoreConfig}.swift`, `Mistty/Models/WindowsStore+Snapshot.swift`, `MisttyDaemon/Main.swift`

**Interface** Reuse WorkspaceSnapshot v2 and v1 migration. `Recovery.decide(owner: OwnerState, checkpoint: CheckpointState, intent: StartIntent) -> StartDecision`, `CheckpointStore.save(_ snapshot: WorkspaceSnapshot) throws`, `load() throws -> WorkspaceSnapshot?`. Define `OwnerState` (live, missing, uncertain), `CheckpointState` (absent, empty, populated, invalid), `StartIntent` (GUI, CLI, restore, fresh) and `StartDecision` (attach, initialize, import, choose, recoveryRequired, restore, fresh, refuse).

- [ ] Write `MisttyTests/Daemon/DaemonRecoveryTests.swift` with these assertions.

```swift
func testEmptyOwnerAndLostDaemon() throws {
  XCTAssertEqual(liveEmpty, .attach)
  XCTAssertEqual(bareStart, .recoveryRequired)
  XCTAssertEqual(unansweredCheckpoint, original)
  XCTAssertNotEqual(restored.instance, old.instance)
  XCTAssertEqual(liveResumeCount, 0)
}
```

- [ ] Run `mistty_check swift test --filter DaemonRecoveryTests`. Confirm the missing behavior fails testEmptyOwnerAndLostDaemon.
- [ ] Persist owner-private atomic per-variant checkpoints. Commit structural closes before acknowledging them, invalidate stale deferred writes and coalesce metadata.
- [ ] Keep terminal contents and keystrokes out of this schema. A live workspace wins even if empty. Accept a one-time first GUI import of decoded AppKit data.
- [ ] Wire the sender in task 15. On first explicit headless start create empty state. After loss with a nonempty checkpoint, require restore or fresh under the owner lock. Protect unreadable and unknown versions. Reuse CWD fallback, allowlist, SSH, Claude and Codex resume rules only for cold jobs.
- [ ] Test partial writes, explicit empty markers, interrupted recovery, duplicate requests and late metadata after close.
- [ ] Run `mistty_check swift test --filter DaemonRecoveryTests`. Require a green run.
- [ ] Commit `separate cold recovery from live attachment`.

## Phase III — Opt-in native frontend

Connect the proven daemon and GUI. Keep the direct mode and its regression tests working throughout.

### Task 15 — Launch and stop the bundled daemon deliberately

**Files** `MisttyShared/Daemon/{DaemonLauncher,DaemonMode}.swift`, `MisttyShared/IPCConstants.swift`, `MisttyDaemon/Main.swift`, `Mistty/Config/MisttyConfig.swift`, `Mistty/Services/IPCListener.swift`, `Mistty/App/{AppDelegate,MisttyApp}.swift`, `MisttyCLI/{IPCClient,MisttyCLI,Commands/DaemonCommand}.swift`, `justfile`, `docs/config-example.toml`

**Interface** Consume tasks 4 and 14. `DaemonLauncher.connectOrStart(_ intent: StartIntent) async throws -> Welcome`. Default `enabled` under `[daemon]` to `false` and `mistty-cli daemon start [--restore|--fresh]`, `daemon status`, `daemon stop [--yes]`.

- [ ] Write `MisttyTests/Daemon/DaemonLaunchTests.swift` with these assertions.

```swift
func testRaceRecoveryAndVariantIsolation() throws {
  XCTAssertEqual(startedPIDs.count, 1)
  XCTAssertNotEqual(dev.socket, release.socket)
  XCTAssertEqual(launchesOnHookFailure, 0)
  XCTAssertFalse(unconfirmedStop.terminated)
}
```

- [ ] Run `mistty_check swift test --filter DaemonLaunchTests`. Confirm the missing behavior fails testRaceRecoveryAndVariantIsolation.
- [ ] Parse the startup flag in MisttyShared for both clients. Bundle and sign misttyd before signing each app. Discover the helper relative to the resolved executable.
- [ ] Run the detached helper with its own session, redirected standard streams and no inherited application descriptors.
- [ ] Use a probe for CLI start/status so no GUI slot is consumed.
- [ ] Connect first, respecting a running daemon even after config changes.
- [ ] Require both direct and daemon listeners to acquire the lock.
- [ ] Keep existing CLI auto-launch only in direct mode.
- [ ] Defer default windows and AppKit decoding until recovery is resolved.
- [ ] Send the one-time import only to an initializing daemon.
- [ ] Show recovery choices after loss.
- [ ] Refuse both start flags together.
- [ ] Require a count-bearing confirmation for nonempty end-all, invalidate on changed workspace revision and clear restore state on confirmed stop.
- [ ] Keep the GUI activation gated to the development fixture until task 17.
- [ ] Verify actual bundled quit and force quit. Switch to a per-user launch agent only if the detached helper fails that test.
- [ ] Run `mistty_check swift test --filter DaemonLaunchTests`. Require a green run.
- [ ] Commit `launch and manage the opt-in daemon without replacing live jobs`.

### Task 16 — Render a replica and route workspace commands

**Files** `Mistty/Daemon/{WorkspaceReplica,DaemonClient,WindowCoordinator}.swift`, `Mistty/App/{MisttyApp,AppDelegate,WindowRootView,WindowCommand,ContentView}.swift`, `Mistty/Support/WindowAccessor.swift`, `Mistty/Models/{WindowsStore,WindowState,MisttySession,MisttyTab,MisttyPane,PopupState}.swift`, `Mistty/Services/StateRestorationObserver.swift`, `Mistty/Views/{SessionManager/SessionManagerViewModel,Sidebar/SidebarView,TabBar/TabBarView,Popup/PopupOverlayView}.swift`

**Interface** Consume `WorkspaceChange` and `WorkspaceRequest`. `@MainActor WorkspaceReplica.apply(_ change: WorkspaceChange) throws`, `send(_ command: WorkspaceCommand) async throws`, `WindowCoordinator.reconcile(_ state: WorkspaceState)`. Keep an attachment-scoped initial snapshot separate from subsequent revisions.

- [ ] Write `MisttyTests/Daemon/WorkspaceReplicaTests.swift` with these assertions.

```swift
func testQuitAndExplicitClose() throws {
  XCTAssertEqual(commandsOnUnmount, [])
  XCTAssertEqual(commandsOnQuit, [])
  XCTAssertEqual(explicitCloses, [windowID])
  XCTAssertEqual(resyncsAfterGap, 1)
  XCTAssertEqual(visibleWindowIDs, expectedIDs)
}
```

- [ ] Run `mistty_check swift test --filter WorkspaceReplicaTests`. Confirm the missing behavior fails testQuitAndExplicitClose.
- [ ] Maintain observable view adapters keyed by identity. Reconcile windows by logical ID and suppress feedback from remote changes.
- [ ] Wire terminal commands, menus, sidebar, tab drag, session manager, popup and layout actions through send in daemon mode. Never spawn jobs by reading a pane property.
- [ ] Route user window-close intent explicitly and disable daemon mutations from WindowRootView.onDisappear. Detach on quit, activate the existing GUI on a second launch and add Quit and End All Sessions.
- [ ] Use the daemon’s recently closed stack. On revision gap replace state. Disconnect during a pending close must re-read state before any further command.
- [ ] Run `mistty_check swift test --filter WorkspaceReplicaTests`. Require a green run.
- [ ] Commit `render the authoritative workspace without coupling teardown to close`.

### Task 17 — Attach visible panes and restore interactive behavior

**Files** `Mistty/Daemon/{RemoteSurface,DaemonClient,WorkspaceReplica}.swift`, `Mistty/Views/Terminal/{TerminalSurfaceView,TerminalSurfaceRepresentable,PaneLayoutView,PaneView}.swift`, `Mistty/App/GhosttyApp.swift`, `Mistty/Services/{AttentionFocus,NotificationService,ClipboardPermissionCoordinator}.swift`, `MisttyDaemonCore/{CLIService,AttachmentServer}.swift`

**Interface** Reuse `subscribe(_:)` and `RemoteSurface.accept(_:)`. `WorkspaceReplica.setVisible(_ panes: [PaneIdentity])` updates subscriptions. `DaemonClient.reportFocus(_ pane: PaneIdentity?, through sequence: UInt64)` conveys actual review.

- [ ] Write `MisttyTests/Daemon/VisiblePaneTests.swift` with these assertions.

```swift
func testSwitchHideAndReveal() throws {
  XCTAssertEqual(subscribed, [visible])
  XCTAssertEqual(spawnsOnReveal, 0)
  XCTAssertTrue(hidden.jobAlive)
  XCTAssertEqual(reportsWhileUnfocused, 0)
  XCTAssertEqual(copyText, expectedText)
}
```

- [ ] Run `mistty_check swift test --filter VisiblePaneTests`. Confirm the missing behavior fails testSwitchHideAndReveal.
- [ ] Enable the opt-in setting in both builds. Use the remote surface path for every visible split and popup.
- [ ] Send focus, input, IME, mouse, sizing and paste through the approved paths.
- [ ] Reuse local selection, search, pinning, copy mode and Metal rendering.
- [ ] Fetch viewport text for an attached scrolled pane via a bounded GUI request with live-grid fallback.
- [ ] Track title, CWD and Attention via workspace changes, preserving unread items until true focus.
- [ ] Reload daemon terminal settings in sequence and forward UI reload events.
- [ ] Test hidden writes, split reveal, scrolled viewport, popup overlay focus, stale responses, switching displays and non-default keyboard modes.
- [ ] Run `mistty_check swift test --filter VisiblePaneTests`. Require a green run.
- [ ] Commit `connect live pane subscriptions and local interaction`.

## Phase IV — Upgrade and release checks

### Task 18 — Protect live sessions during bundle upgrades

**Files** `MisttyShared/Daemon/Handshake.swift`, `MisttyDaemonCore/AttachmentServer.swift`, `Mistty/Daemon/{DaemonClient,WindowCoordinator}.swift`, `MisttyDaemon/Main.swift`, `Tests/Daemon/upgrade.sh`, `MisttyShared/Daemon/UpgradePolicy.swift`

**Interface** Extend Hello and Welcome with build versions and tested codec IDs. `UpgradePolicy.decide(activeSessions: Int, attached: Bool, newerBundle: Bool) -> UpgradeAction`. Actions are keepOwner or exitWhenIdle. Handle incompatibility separately during negotiation.

- [ ] Write `MisttyTests/Daemon/DaemonUpgradeTests.swift` with these assertions.

```swift
func testOldOwnerWithNewBundle() throws {
  XCTAssertEqual(incompatible.action, .keepOwner)
  XCTAssertEqual(afterRejection.pid, original.pid)
  XCTAssertEqual(whileAttached, .keepOwner)
  XCTAssertEqual(drained, .exitWhenIdle)
}
```

- [ ] Run `mistty_check swift test --filter DaemonUpgradeTests`. Confirm the missing behavior fails testOldOwnerWithNewBundle.
- [ ] Keep a compatible old daemon through GUI and CLI replacement. Schedule retirement only with no sessions and no GUI. Report both versions and recovery options on incompatibility without changing sockets or starting recovery.
- [ ] Add an isolated test replacing a fixture bundle in place while jobs run.
- [ ] Verify new CLI, new pane resources, old pane hooks, original PID, reconnect after a rejected handshake and next idle launch. Use two builds of the branch with different build IDs for the first release. Thereafter require a previous supported daemon fixture and a tested reader before changing codec.
- [ ] Run `mistty_check swift test --filter DaemonUpgradeTests && mistty_check bash Tests/Daemon/upgrade.sh`. Use only private copies of built fixtures.
- [ ] Require a green test and PASS from the two-build run.
- [ ] Commit `keep busy daemons alive across compatible updates`.

### Task 19 — Measure snapshot cost and enable incremental history

**Files** `MisttyDaemonCore/{PaneSubscription,HeadlessTerminal}.swift`, `Mistty/Daemon/{RemoteSurface,DaemonClient}.swift`, `patches/ghostty/0009-remote-history.patch`, `Tests/Daemon/performance.sh`, `justfile`

**Interface** Retain the full decoder as a reference. Extend task 6 with `ghostty_surface_remote_history(surface, chunk, len, final)` returning a status. `just daemon-profile` compares full decode to READY-first attachment.

- [ ] Write `MisttyTests/Daemon/IncrementalHistoryTests.swift` with these assertions.

```swift
func testReadyThenLiveThenHistory() throws {
  XCTAssertEqual(firstFrame.grid, full.grid)
  XCTAssertEqual(final.cursor, reference.cursor)
  XCTAssertEqual(final.history, reference.history)
  XCTAssertEqual(staleImageWrites, 0)
}
```

- [ ] Run `mistty_check swift test --filter IncrementalHistoryTests`. Confirm the missing behavior fails testReadyThenLiveThenHistory.
- [ ] Measure baseline with 1, 10 and 50 panes, one visible and 10,000 lines of retained output each.
- [ ] Capture peak RSS, PTY pause, first usable frame, input latency and descriptor counts.
- [ ] Split at READY using Ghostty’s decoder boundaries. Add a second remote initializer that accepts the READY prefix. Keep the task 6 FINISH-only initializer unchanged for fallback.
- [ ] Keep the decoder and terminal alive through FINISH. Permit live events between complete history records. Ignore safely discarded pages and replaced images, resync on decode failure.
- [ ] Generate patch 0009 relative to 0008 using only tracked source files.
- [ ] Test history truncation separately from the unchanged-history case.
- [ ] Keep full decode if the bridge cannot prove parity.
- [ ] Configure bounded scrollback per pane, constrain concurrent transfers and repeat measurements in release mode.
- [ ] Run `mistty_check just build-daemon-libs && mistty_check swift test --filter IncrementalHistoryTests && mistty_check just daemon-profile`.
- [ ] Require passing parity tests and a timing and memory comparison. Disable progressive application if histories diverge unexpectedly.
- [ ] Commit `validate progressive history against full terminal restoration`.

### Task 20 — Run the release matrix and retire proof-only paths

**Files** `Tests/Daemon/{acceptance.sh,continuity.sh,upgrade.sh}`, `justfile`, `.github/workflows/ci.yml`, `Mistty/App/MisttyApp.swift`, `Mistty/Daemon/ProofWindow.swift`, `MisttyDaemon/{Main,Probe}.swift`, `README.md`

**Interface** Replace the debug window and one-pane launch switches with the production opt-in path in `just daemon-proof`. Retain isolated test fixtures outside the release executable. `just daemon-acceptance` runs headless checks plus the local GUI matrix.

- [ ] Write the testBundledWorkspace fixture in `Tests/Daemon/acceptance.sh` with these assertions.

```bash
test "$original_jobs" = "$reattached_jobs" && \
  test "$new_hook_events" = 1 && \
  test "$orphaned_jobs" = 0 && \
  test "$unexpected_relaunches" = 0
```

- [ ] Run `mistty_check bash Tests/Daemon/acceptance.sh --negative-control`. Require the negative control to detect the broken invariant.
- [ ] Use isolated user data, config, checkpoint and socket paths throughout. Start with two windows, multiple splits, a hidden popup, two simulated agents in the same directory and a counter.
- [ ] Run detached CLI create, resize, send, read, close and review.
- [ ] Exercise normal quit, GUI crash, compatible upgrade, incompatible rejection, daemon loss with restore and fresh choices, explicit end-all and direct-mode rollback. Remove ProofWindow and debug proof launch switches after converting the harness.
- [ ] Keep the test-only VT probe for the subprocess suite.
- [ ] Ensure release artifacts contain no proof entry point. Document opt-in, detach, recovery, upgrade limits and stop commands.
- [ ] Run headless tests in CI and keep native UI checks local.
- [ ] Verify code signing in both bundles.
- [ ] Run `mistty_check swift build && mistty_check swift test && mistty_check just bundle && mistty_check just bundle-release && mistty_check just daemon-acceptance`. First detect a deliberately changed fixture PID.
- [ ] Require zero Swift failures, signed dev and release bundles, isolated endpoints and PASS. Manually verify configured SSH test host, IME, selection, search, copy mode, mouse, clipboard prompts, focus, notifications, theme reload and Neovim across relaunch.
- [ ] Record skipped checks honestly.
- [ ] Keep opt-in until these pass.
- [ ] Commit `gate daemon mode on real workspace continuity and fallback tests`.
