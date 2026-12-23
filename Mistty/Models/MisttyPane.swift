import AppKit
import Darwin
import Foundation
import MisttyShared

@Observable
@MainActor
final class MisttyPane: Identifiable {
  let id: Int
  let identity: PaneIdentity
  let isDaemonBacked: Bool
  /// Directory passed to ghostty at surface creation. Doesn't track `cd`s.
  var directory: URL?
  /// Live CWD reported via OSC 7 / ghostty's `GHOSTTY_ACTION_PWD`. `nil` until
  /// the shell emits its first PWD report. Used by split/new-tab to inherit
  /// the focused pane's current location instead of the initial session dir.
  var currentWorkingDirectory: URL?
  let programResume = ProgramResume()
  var command: String?
  /// When true, use ghostty's `cfg.command` (exec via `/bin/sh -c`).
  /// When false, send the command as `cfg.initial_input` so a login shell
  /// runs it — used by SSH panes where the shell must stay alive after
  /// the command exits.
  var useCommandField: Bool = true

  /// When `useCommandField == false`, controls whether the command is sent
  /// to the login shell as `exec <cmd>` (replaces the shell — pane dies
  /// when the command exits) or `<cmd>` (runs as a normal shell child —
  /// pane survives with a shell prompt when the command exits). SSH panes
  /// want `exec`; restored panes (e.g. nvim) want to fall through to a
  /// shell so the user isn't kicked out of the pane on `:q`.
  var execInitialInput: Bool = true
  /// When true, the pane stays open after its process exits and shows
  /// "press any key to close". When false (default, matching ghostty's own
  /// default), the pane closes as soon as the process exits — so typing
  /// `exit` in a regular shell pane closes it like you'd expect. Popups
  /// that want to linger (`close_on_exit = false`) flip this to true.
  ///
  /// Relies on the Mistty libghostty patch that stops unconditionally
  /// forcing `wait-after-command = true` whenever `cfg.command` is set.
  var waitAfterCommand: Bool = false

  var processTitle: String?
  var attention = PaneAttention()

  private(set) var agentLaunch: (launch: AgentLaunch, agent: String, isManual: Bool)?
  var pendingAgentSession: AgentSessionSnapshot?
  @ObservationIgnored
  private var agentExitSource: (any DispatchSourceProcess)?
  @ObservationIgnored
  private var agentGroupTimer: (any DispatchSourceTimer)?

  /// Per-pane copy-mode state. Lives on the pane so each pane can keep its
  /// own scroll position / cursor / selection across focus switches: while
  /// you're focused on a different pane, this pane's overlay is hidden but
  /// state stays put. Coming back via Ctrl-hjkl resumes copy mode where it
  /// left off.
  var copyModeState: CopyModeState?
  var isCopyModeActive: Bool { copyModeState != nil }

  /// Foreground process group of the pane's tty. `-1` when the surface hasn't
  /// started yet or has exited. Reads without forcing surface allocation.
  var foregroundPgid: pid_t {
    surfaceViewIfLoaded?.foregroundPgid ?? -1
  }

  func isForegroundGroup(_ pgid: pid_t) -> Bool {
    pgid > 0 && foregroundPgid == pgid && (kill(-pgid, 0) == 0 || errno == EPERM)
  }

  var isRunningNeovim: Bool {
    TerminalTitle.isNeovim(processTitle)
  }

  /// True when the local foreground process is a network-shell wrapper
  /// (ssh / et / mosh-client). The OSC-driven `processTitle` field can
  /// reflect a remote program's title — a remote nvim shows up as
  /// `processTitle = "nvim"` locally, which would make smart-splits
  /// pass Ctrl-hjkl through to ssh blindly. Gating the passthrough on
  /// this property keeps remote nvim sessions navigating Mistty's local
  /// panes instead.
  var isInRemoteShell: Bool {
    if isDaemonBacked { return daemonRemoteShell }
    // Resolving the foreground process is a multi-syscall walk (tcgetpgrp,
    // proc_listpids, per-member describe). The ctrl-hjkl nav monitor reads
    // this per keypress (incl. autorepeat) while nvim is focused, so cache
    // the verdict briefly — foreground-process churn is human-timescale.
    let now = ContinuousClock.now
    if let cached = remoteShellCache, now - cached.at < .seconds(2) {
      return cached.value
    }
    let value: Bool
    if let fp = ForegroundProcessResolver.current(for: self) {
      value = ForegroundProcessResolver.remoteShellExecutables.contains(fp.executable)
    } else {
      value = false
    }
    remoteShellCache = (value, now)
    return value
  }

  private(set) var hasForegroundScrollAgent = false

  private var daemonRemoteShell = false

  @ObservationIgnored
  private var remoteShellCache: (value: Bool, at: ContinuousClock.Instant)?

  init(id: Int) {
    self.id = id
    identity = PaneIdentity(id: id, instance: UUID())
    isDaemonBacked = false
  }

  init(remote identity: PaneIdentity) {
    self.identity = identity
    id = identity.id
    isDaemonBacked = true
  }

  func project(_ pane: WorkspacePane) {
    directory = pane.directory
    currentWorkingDirectory = pane.currentWorkingDirectory
    processTitle = pane.processTitle
    daemonRemoteShell = pane.remoteShell ?? false
    hasForegroundScrollAgent = pane.foregroundScrollAgent
      ?? ForegroundProcessResolver.supportsAgentScroll(pane.attention.agent)
    attention = pane.attention
  }

  func registerAgent(
    pid: pid_t, agent: String, store: WindowsStore,
    manualGroupIsForeground: (@MainActor @Sendable () -> Bool)? = nil
  ) -> AgentLaunch? {
    let launch = AgentLaunch(identity: identity, generation: UUID(), pid: pid)
    guard launch.isAlive || manualGroupIsForeground?() == true else { return nil }

    let source = DispatchSource.makeProcessSource(identifier: launch.pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self, weak store] in
      MainActor.assumeIsolated {
        guard let self, let store else { return }
        self.agentLeaderExited(launch, store: store, manualGroupIsForeground: manualGroupIsForeground)
      }
    }
    source.activate()

    let leaderAlive = launch.isAlive
    guard leaderAlive || manualGroupIsForeground?() == true else {
      source.cancel()
      return nil
    }

    let resuming = agentLaunch == nil && manualGroupIsForeground == nil
      && pendingAgentSession?.agent == agent
    cancelAgentLaunch(keepingPendingSession: resuming)
    agentLaunch = (launch, agent, manualGroupIsForeground != nil)
    agentExitSource = source
    if !resuming { store.record(.exit, paneID: id, viewed: false) }
    if !leaderAlive {
      agentLeaderExited(launch, store: store, manualGroupIsForeground: manualGroupIsForeground)
    }
    return agentLaunch?.launch
  }

  private func agentLeaderExited(
    _ launch: AgentLaunch, store: WindowsStore,
    manualGroupIsForeground: (@MainActor @Sendable () -> Bool)?
  ) {
    guard store.pane(byId: id)?.pane === self,
      agentLaunch?.launch.accepts(launch.identity, generation: launch.generation) == true
    else { return }
    agentExitSource?.cancel()
    agentExitSource = nil
    guard let manualGroupIsForeground, manualGroupIsForeground() else {
      endAgent(launch.identity, generation: launch.generation, store: store)
      return
    }
    guard agentGroupTimer == nil else { return }

    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
    timer.setEventHandler { [weak self, weak store] in
      MainActor.assumeIsolated {
        guard let self, let store, store.pane(byId: self.id)?.pane === self,
          self.agentLaunch?.launch.accepts(launch.identity, generation: launch.generation) == true,
          !manualGroupIsForeground()
        else { return }
        self.endAgent(launch.identity, generation: launch.generation, store: store)
      }
    }
    agentGroupTimer = timer
    timer.activate()
  }

  func bindAgentSession(_ sessionID: String?, starting: Bool) -> Bool {
    guard var current = agentLaunch,
      current.launch.bindSession(sessionID, starting: starting)
    else { return false }
    if current.launch.sessionID != agentLaunch?.launch.sessionID {
      agentLaunch = current
    }
    pendingAgentSession = nil
    return true
  }

  var restorableAgentSession: AgentSessionSnapshot? {
    if let current = agentLaunch {
      guard !current.isManual, current.launch.isAlive else { return nil }
      if let surface = surfaceViewIfLoaded {
        let pgid = surface.foregroundPgid
        guard pgid > 0, getpgid(current.launch.pid) == pgid else { return nil }
      }
    }
    guard let agent = agentLaunch?.agent ?? pendingAgentSession?.agent,
      let id = agentLaunch?.launch.sessionID ?? pendingAgentSession?.sessionID
    else { return nil }
    let session = AgentSessionSnapshot(
      agent: agent, sessionID: id,
      completion: attention.status == .done ? (attention.agentUnread ? .unread : .reviewed) : nil)
    return session.resumeCommand == nil ? nil : session
  }

  func endAgentSession(store: WindowsStore) {
    pendingAgentSession = nil
    agentLaunch?.launch.endSession()
    AgentTrace.log(id, "Claude session ended, awaiting SessionStart")
    store.record(.exit, paneID: id, viewed: false)
  }

  @discardableResult
  func endAgent(_ identity: PaneIdentity, generation: UUID, store: WindowsStore) -> Bool {
    guard agentLaunch?.launch.accepts(identity, generation: generation) == true else { return false }
    cancelAgentLaunch()
    store.record(.exit, paneID: id, viewed: false)
    return true
  }

  private func cancelAgentLaunch(keepingPendingSession: Bool = false) {
    if !keepingPendingSession { pendingAgentSession = nil }
    agentExitSource?.cancel()
    agentExitSource = nil
    agentGroupTimer?.cancel()
    agentGroupTimer = nil
    agentLaunch = nil
  }

  /// Backing storage. `nil` until something reads `surfaceView` for the
  /// first time. Read via `surfaceViewIfLoaded` when you need to peek
  /// without forcing allocation.
  @ObservationIgnored
  private var _surfaceView: TerminalSurfaceView?

  private(set) var remoteCursor: PaneCursor?
  var connectionMessage: String?

  func installRemote(_ view: TerminalSurfaceView, cursor: PaneCursor) {
    view.pane = self
    _surfaceView = view
    remoteCursor = cursor
    connectionMessage = nil
  }

  func discardRemote() {
    copyModeState = nil
    _surfaceView?.tearDownSurface()
    _surfaceView = nil
    remoteCursor = nil
  }

  /// The persistent terminal surface view for this pane. Created on first
  /// access so the ghostty surface lives for the lifetime of the pane,
  /// surviving SwiftUI view rebuilds.
  var surfaceView: TerminalSurfaceView {
    if let existing = _surfaceView { return existing }
    if isDaemonBacked {
      let view = TerminalSurfaceView(disconnected: identity)
      view.pane = self
      _surfaceView = view
      return view
    }
    // Restore-aware spawn dir: when a pane is materialized after state
    // restoration, currentWorkingDirectory holds the live CWD from save
    // time (where we want the new shell to come up). For fresh panes
    // currentWorkingDirectory is nil until OSC 7 fires, so we fall
    // through to `directory` (the initial directory). Keeps session
    // labels anchored to `directory` while still honouring `cd`s across
    // restart.
    let spawnDirectory = currentWorkingDirectory ?? directory
    let view = TerminalSurfaceView(
      frame: .zero,
      paneIdentity: identity,
      resumeToken: MisttyConfig.current.restore.programResume ? programResume.start() : nil,
      workingDirectory: spawnDirectory,
      command: useCommandField ? command : nil,
      initialInput: useCommandField ? nil : command,
      execInitialInput: execInitialInput,
      waitAfterCommand: waitAfterCommand
    )
    view.pane = self
    _surfaceView = view
    if pendingAgentSession != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
        guard let self, self.agentLaunch == nil, self.pendingAgentSession != nil else { return }
        self.pendingAgentSession = nil
        self.attention.apply(.exit, viewed: false, sequence: 0)
      }
    }
    return view
  }

  /// Peek at the surface view without forcing creation. Returns nil if
  /// nothing has called `surfaceView` yet.
  var surfaceViewIfLoaded: TerminalSurfaceView? { _surfaceView }

  /// Eagerly tear down the libghostty surface + drop our reference to
  /// the `TerminalSurfaceView`. Idempotent. Called from `closePane` so
  /// the heavy resources (renderer + io threads, IOSurface textures)
  /// are released immediately even if SwiftUI's view-tree cache keeps
  /// this `MisttyPane` instance alive — the 17-day-old `~9GB` scenario
  /// was driven by those resources accumulating after every close.
  func releaseResources() {
    programResume.stop()
    cancelAgentLaunch()
    attention.apply(.exit, viewed: false, sequence: 0)
    _surfaceView?.tearDownSurface()
    _surfaceView = nil
  }

  /// Route keyboard input to this pane's surface. Safe to call on the
  /// next runloop tick so the view has a chance to be hosted in a window
  /// (e.g. after a tab switch).
  func focusKeyboardInput() {
    if isDaemonBacked && remoteCursor == nil { return }
    DispatchQueue.main.async { [surfaceView] in
      if surfaceView.isRemoteSurface {
        guard let window = surfaceView.window, surfaceView.remote != nil, surfaceView.isActive,
              !AttentionFocus.hasTextResponder(in: window) else { return }
      }
      surfaceView.window?.makeFirstResponder(surfaceView)
    }
  }
}
