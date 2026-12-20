import AppKit
import GhosttyKit
import MisttyShared

// MARK: - C Callbacks (top-level, no captures)

/// Stashed so the C action callback can push our config back through
/// `ghostty_app_update_config` without reaching into the main-actor-isolated
/// `GhosttyAppManager.shared`. Written once during manager init.
nonisolated(unsafe) private var sharedGhosttyConfig: ghostty_config_t?

/// Called from a background thread when ghostty needs attention.
/// Must dispatch to main thread.
private let wakeupCallback: ghostty_runtime_wakeup_cb = { userdata in
  guard let userdata else { return }
  let manager = Unmanaged<GhosttyAppManager>.fromOpaque(userdata).takeUnretainedValue()
  DispatchQueue.main.async {
    manager.tick()
  }
}

/// Called when ghostty wants the apprt to perform an action.
private let actionCallback: ghostty_runtime_action_cb = { app, target, action in
  switch action.tag {
  case GHOSTTY_ACTION_RENDER:
    return true

  case GHOSTTY_ACTION_SET_TITLE:
    if target.tag == GHOSTTY_TARGET_SURFACE {
      let surface = target.target.surface
      if let title = action.action.set_title.title {
        let titleStr = String(cString: title)
        // Resolve userdata NOW — `surface` is only guaranteed valid for
        // the duration of this callback. The main thread can free it
        // (tearDownSurface) before the async block runs, which made the
        // deferred ghostty_surface_userdata call a use-after-free. The
        // retain keeps the Swift view alive across the hop; the C
        // surface pointer is never touched after this callback returns.
        guard let userdata = ghostty_surface_userdata(surface) else { return true }
        let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
        DispatchQueue.main.async {
          let view = unmanagedView.takeRetainedValue()
          guard !view.isRemoteSurface else { return }
          NotificationCenter.default.post(
            name: .ghosttySetTitle,
            object: nil,
            userInfo: ["paneID": view.pane?.id as Any, "title": titleStr]
          )
        }
      }
    }
    return true

  case GHOSTTY_ACTION_CLOSE_WINDOW:
    return true

  case GHOSTTY_ACTION_CELL_SIZE,
    GHOSTTY_ACTION_SIZE_LIMIT,
    GHOSTTY_ACTION_INITIAL_SIZE,
    GHOSTTY_ACTION_MOUSE_SHAPE,
    GHOSTTY_ACTION_MOUSE_VISIBILITY:
    return true

  case GHOSTTY_ACTION_RING_BELL:
    if target.tag == GHOSTTY_TARGET_SURFACE {
      let surface = target.target.surface
      // See GHOSTTY_ACTION_SET_TITLE for the userdata-resolution rationale.
      guard let userdata = ghostty_surface_userdata(surface) else { return true }
      let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
      DispatchQueue.main.async {
        let view = unmanagedView.takeRetainedValue()
        guard !view.isRemoteSurface else { return }
        NotificationCenter.default.post(
          name: .ghosttyRingBell,
          object: nil,
          userInfo: ["paneID": view.pane?.id as Any]
        )
      }
    }
    return true

  case GHOSTTY_ACTION_PROGRAM_RESUME:
    guard target.tag == GHOSTTY_TARGET_SURFACE,
      let userdata = ghostty_surface_userdata(target.target.surface),
      let ptr = action.action.program_resume.ptr
    else { return false }
    let body = Data(bytes: ptr, count: action.action.program_resume.len)
    let view = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    DispatchQueue.main.async { [weak view] in
      guard let view, let pane = view.pane, pane.surfaceViewIfLoaded === view,
        MisttyConfig.current.restore.programResume
      else { return }
      pane.programResume.receive(body, foregroundPgid: view.foregroundPgid)
    }
    return true

  case GHOSTTY_ACTION_PWD:
    if target.tag == GHOSTTY_TARGET_SURFACE {
      let surface = target.target.surface
      if let pwd = action.action.pwd.pwd {
        let pwdStr = String(cString: pwd)
        // See GHOSTTY_ACTION_SET_TITLE for the userdata-resolution rationale.
        guard let userdata = ghostty_surface_userdata(surface) else { return true }
        let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
        DispatchQueue.main.async {
          let view = unmanagedView.takeRetainedValue()
          guard !view.isRemoteSurface else { return }
          NotificationCenter.default.post(
            name: .ghosttyPwd,
            object: nil,
            userInfo: ["paneID": view.pane?.id as Any, "pwd": pwdStr]
          )
        }
      }
    }
    return true

  case GHOSTTY_ACTION_SCROLLBAR:
    if target.tag == GHOSTTY_TARGET_SURFACE {
      let surface = target.target.surface
      let sb = action.action.scrollbar
      // See GHOSTTY_ACTION_SET_TITLE for the userdata-resolution rationale.
      guard let userdata = ghostty_surface_userdata(surface) else { return true }
      let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
      DispatchQueue.main.async {
        let view = unmanagedView.takeRetainedValue()
        view.scrollbarState = ScrollbarState(total: sb.total, offset: sb.offset, len: sb.len)
        // This action fires for every output chunk (thousands/sec during a
        // fast build) and was broadcast app-wide. Its only consumer is the
        // copy-mode hint rescan, which no-ops unless the pane is hinting —
        // so skip the post unless the emitting pane is actually hinting.
        if view.pane?.copyModeState?.isHinting == true {
          NotificationCenter.default.post(name: .misttyScrollChanged, object: nil)
        }
      }
    }
    return true

  case GHOSTTY_ACTION_RELOAD_CONFIG:
    // `ghostty_app_set_color_scheme` bumps `core_app.config_conditional_state`
    // and fires `reload_config(.soft)` so the apprt can push the new state
    // into `app.config._conditional_state`. Without that sync, the next
    // `ghostty_surface_new` sees a state mismatch and ghostty's `Surface.init`
    // rebuilds the config via `changeConditionalState` — which replays the
    // config load steps and DROPS the per-surface `cfg.initial_input` /
    // `cfg.command` we set for popups, so the shell spawns empty.
    // Mirror ghostty's own macOS apprt: on soft reload, push our existing
    // config back through `ghostty_app_update_config`.
    if action.action.reload_config.soft, let cfg = sharedGhosttyConfig {
      ghostty_app_update_config(app, cfg)
    }
    return true

  case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
    if target.tag == GHOSTTY_TARGET_SURFACE {
      let surface = target.target.surface
      let notification = action.action.desktop_notification
      // Convert the C strings synchronously — `action` is only valid for the
      // duration of this callback.
      let title = notification.title.map { String(cString: $0) } ?? ""
      let body = notification.body.map { String(cString: $0) } ?? ""
      // See GHOSTTY_ACTION_SET_TITLE for the userdata-resolution rationale.
      guard let userdata = ghostty_surface_userdata(surface) else { return true }
      let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
      DispatchQueue.main.async {
        let view = unmanagedView.takeRetainedValue()
        guard !view.isRemoteSurface else { return }
        NotificationCenter.default.post(
          name: .ghosttyDesktopNotification,
          object: nil,
          userInfo: ["paneID": view.pane?.id as Any, "title": title, "body": body]
        )
      }
    }
    return true

  default:
    return false
  }
}

/// Clipboard read callback — libghostty invokes this for `paste_from_clipboard`
/// (default Cmd+V), OSC-52 reads, and kitty OSC-5522 reads/listings, passing
/// the MIME types it wants served (text-like types arrive as `text/plain`)
/// and whether to include the available-types listing. We only serve the
/// pasteboard's plain text; macOS has no primary selection, so `PRIMARY` reads
/// are `UNSUPPORTED`. A non-`STARTED` result leaves no request open: the core
/// answers a kitty read itself (ENOSYS for `UNSUPPORTED`, an empty read for
/// `UNAVAILABLE`), an OSC-52 read gets no reply, and a paste binding reports
/// not-performed (the default `performable` Cmd+V passes the key through).
/// Otherwise we complete with confirmed=false; if ghostty needs confirmation
/// (unsafe paste, or `clipboard-read = ask`) it routes the same `state` back
/// through `confirm_read_clipboard_cb` synchronously, before the completion
/// returns.
private let readClipboardCallback: ghostty_runtime_read_clipboard_cb = {
  userdata, location, state, mimes, mimesLen, list in
  guard let userdata, let state else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
  let view = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
  guard let surface = view.surface, location != GHOSTTY_CLIPBOARD_PRIMARY else {
    return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
  }
  if view.isRemoteSurface {
    guard Thread.isMainThread, MainActor.assumeIsolated({ view.acceptsKeyboardInput }) else {
      return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
    }
  }
  guard
    let payload = GhosttyClipboard.payload(
      requested: GhosttyClipboard.strings(mimes, count: mimesLen),
      list: list,
      pasteboardText: view.isRemoteSurface
        ? MainActor.assumeIsolated { TerminalSurfaceView.pasteboard.string(forType: .string) }
        : NSPasteboard.general.string(forType: .string))
  else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
  if view.isRemoteSurface {
    ghostty_surface_deny_clipboard_request(surface, state)
    MainActor.assumeIsolated {
      if let data = payload.contents.first?.data { view.remotePaste?(data) }
    }
  } else {
    GhosttyClipboard.complete(surface, payload: payload, state: state, confirmed: false)
  }
  return GHOSTTY_CLIPBOARD_READ_STARTED
}

/// Carries the raw clipboard-request `state` pointer across the main-actor
/// hop. `UnsafeMutableRawPointer` isn't `Sendable`, but this is safe: ghostty
/// keeps the request alive until we complete or deny it, and we only hand it
/// back (via `ghostty_surface_complete_clipboard_request` /
/// `ghostty_surface_deny_clipboard_request`) on the main actor.
private struct ClipboardRequestState: @unchecked Sendable {
  let pointer: UnsafeMutableRawPointer
}

/// Clipboard confirm callback — ghostty routes a clipboard request here when
/// it needs confirmation: unsafe paste contents, any OSC-52 / kitty OSC-5522
/// read (the default `clipboard-read = ask`), or a kitty write under a
/// non-default `clipboard-write = ask`. `confirm` carries the would-be
/// completion (contents + available listing, or the contents a write would
/// commit), borrowed only for this call, so it's copied into a
/// `ClipboardPayload` before any hop. `GhosttyClipboard.confirmRoute` picks the
/// path. Cmd+V pastes are user-initiated and writes only replace the clipboard
/// (OSC-52 writes already ignore `confirm` in the write callback), so both
/// auto-confirm (no prompt UI yet) and never reach the read-permission system.
/// Program reads are program-initiated: auto-confirming them hands the user's
/// clipboard (passwords, tokens) to whatever runs in the pane, silently — so
/// they are routed to `ClipboardPermissionCoordinator`, which decides per
/// foreground process using the global `allow_clipboard_read` policy plus any
/// per-process rules/session overrides (prompting the user when the policy is
/// `prompt`).
/// Each request ends in exactly one of `ghostty_surface_complete_clipboard_request`
/// (confirmed=true) or `ghostty_surface_deny_clipboard_request` — unless the
/// surface is torn down first, in which case it's abandoned (see
/// `ClipboardPermissionCoordinator.complete`). Denial frees the core's request
/// state and sends the protocol's denial reply, so the program doesn't hang.
private let confirmReadClipboardCallback: ghostty_runtime_confirm_read_clipboard_cb = {
  userdata, confirm, state, request in
  guard let userdata, let state else { return }
  let view = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
  guard let surface = view.surface else { return }
  guard let confirm else {
    ghostty_surface_deny_clipboard_request(surface, state)
    return
  }
  let c = confirm.pointee
  let payload = ClipboardPayload(
    contents: GhosttyClipboard.contents(c.contents, count: c.contents_len),
    available: GhosttyClipboard.strings(c.available, count: c.available_len))
  switch GhosttyClipboard.confirmRoute(for: request) {
  case .autoConfirm:
    GhosttyClipboard.complete(surface, payload: payload, state: state, confirmed: true)
  case .askReadPermission:
    // Program read: resolve + decide on the main actor (may show a sheet). The
    // payload was copied above and the view is retained across the hop. We
    // must NOT touch @MainActor view state (e.g. `view.pane`, an NSView member)
    // at this nonisolated top level — doing so would make the whole
    // @convention(c) closure main-actor-isolated, which the C function type
    // forbids — so pane/surface are resolved inside the hop.
    let requestState = ClipboardRequestState(pointer: state)
    // Resolve the foreground process NOW, synchronously, while the read is
    // firing — NOT after the main-actor hop. Shell integrations (e.g. atuin)
    // run precmd hooks the instant a command finishes, spawning helpers that
    // join the foreground pgroup; resolving post-hop mis-attributes the read to
    // them. `surface` is valid for this callback's duration. nil = a plain
    // shell prompt (no specific program to name).
    let executable = ForegroundProcessResolver.current(
      foregroundPgid: TerminalSurfaceView.foregroundPgid(of: surface)
    )?.executable
    let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
    Task { @MainActor in
      // `decide` resolves the pane, decides (possibly via a sheet), and completes
      // the request — re-fetching a *live* surface at completion time, since a
      // deferred prompt may outlive the pane (it guards `view.surface` and
      // abandons if torn down rather than risk a use-after-free).
      let view = unmanagedView.takeRetainedValue()
      ClipboardPermissionCoordinator.shared.decide(
        view: view, executable: executable, state: requestState.pointer, payload: payload)
    }
  }
}

/// Clipboard write callback. Writes the text representation picked by
/// `GhosttyClipboard.text(in:)` (the data is length-delimited, not
/// NUL-terminated); other representations are ignored.
let writeClipboardCallback: ghostty_runtime_write_clipboard_cb = {
  userdata, location, content, count, confirm in
  guard let text = GhosttyClipboard.text(in: GhosttyClipboard.contents(content, count: count))
  else { return }
  if let userdata, Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue().isRemoteSurface {
    guard Thread.isMainThread, !confirm else { return }
    MainActor.assumeIsolated {
      TerminalSurfaceView.pasteboard.clearContents()
      TerminalSurfaceView.pasteboard.setString(text, forType: .string)
    }
    return
  }
  let pasteboard = NSPasteboard.general
  pasteboard.clearContents()
  pasteboard.setString(text, forType: .string)
}

/// Close surface callback — shell exited. Retain the view across the
/// main-thread hop; the unretained reference could dangle if the pane is
/// torn down (and the view deallocated) before the block runs.
private let closeSurfaceCallback: ghostty_runtime_close_surface_cb = { userdata, processAlive in
  guard let userdata else { return }
  let unmanagedView = Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).retain()
  DispatchQueue.main.async {
    let view = unmanagedView.takeRetainedValue()
    guard !view.isRemoteSurface else { return }
    NotificationCenter.default.post(
      name: .ghosttyCloseSurface,
      object: nil,
      userInfo: ["paneID": view.pane?.id as Any]
    )
  }
}

// MARK: - Notification Names

extension Notification.Name {
  static let ghosttySetTitle = Notification.Name("ghosttySetTitle")
  static let ghosttyCloseSurface = Notification.Name("ghosttyCloseSurface")
  static let ghosttyRingBell = Notification.Name("ghosttyRingBell")
  static let ghosttyPwd = Notification.Name("ghosttyPwd")
  static let ghosttyDesktopNotification = Notification.Name("ghosttyDesktopNotification")
}

// MARK: - GhosttyAppManager

@MainActor
final class GhosttyAppManager {
  static let shared = GhosttyAppManager()

  nonisolated(unsafe) private(set) var app: ghostty_app_t?
  nonisolated(unsafe) private var config: ghostty_config_t?

  /// Configs from prior reloads. We don't free these synchronously after
  /// `ghostty_app_update_config` because surface message processing may
  /// still hold references. Freed in `deinit`.
  nonisolated(unsafe) private var retiredConfigs: [ghostty_config_t] = []

  /// Retains the KVO subscription that pushes macOS appearance changes to
  /// ghostty. Without this, ghostty never learns the system is dark/light —
  /// our `window-theme = system` default has nothing to resolve against, so
  /// themes like `"light:X,dark:Y"` always fall back to the light variant.
  private var appearanceObserver: NSKeyValueObservation?

  private init() {
    // 1. Initialize ghostty
    let initResult = ghostty_init(0, nil)
    guard initResult == GHOSTTY_SUCCESS else {
      print("[GhosttyAppManager] ghostty_init failed: \(initResult)")
      return
    }

    // 2. Build initial config
    let misttyConfig = MisttyConfig.current
    if let parseError = MisttyConfig.lastParseError {
      let message = describeTOMLParseError(parseError)
      // Defer the alert to the next runloop tick. By then NSApp is set up
      // (it isn't yet during MisttyApp.init, which is what runs GhosttyAppManager.shared).
      // Whether or not the app has fully finished launching at that point,
      // NSApp.activate + NSAlert.runModal both work — the alert blocks the
      // main thread modally; once the user dismisses it, launch continues.
      DispatchQueue.main.async {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Mistty could not parse config.toml"
        alert.informativeText =
          "Falling back to defaults.\n\n\(message)\n\nFile: \(MisttyConfig.configURL.path)"
        alert.addButton(withTitle: "OK")
        alert.runModal()
      }
    }

    guard let cfg = buildGhosttyConfig(from: misttyConfig) else { return }
    self.config = cfg
    sharedGhosttyConfig = cfg

    let diagCount = ghostty_config_diagnostics_count(cfg)
    for i in 0..<diagCount {
      let diag = ghostty_config_get_diagnostic(cfg, i)
      if let msg = diag.message {
        print("[GhosttyAppManager] config diagnostic: \(String(cString: msg))")
      }
    }

    // 3. Build runtime config with C callbacks
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    var runtimeCfg = ghostty_runtime_config_s(
      userdata: selfPtr,
      supports_selection_clipboard: false,
      wakeup_cb: wakeupCallback,
      action_cb: actionCallback,
      read_clipboard_cb: readClipboardCallback,
      confirm_read_clipboard_cb: confirmReadClipboardCallback,
      write_clipboard_cb: writeClipboardCallback,
      close_surface_cb: closeSurfaceCallback
    )

    // 4. Create the app
    self.app = ghostty_app_new(&runtimeCfg, cfg)
    if self.app == nil {
      print("[GhosttyAppManager] ghostty_app_new failed")
    }

    // 5. Push the current (and future) macOS appearance to ghostty. `.initial`
    // fires synchronously so the first surface already sees the right scheme.
    self.appearanceObserver = NSApplication.shared.observe(
      \.effectiveAppearance,
      options: [.new, .initial]
    ) { [weak self] _, change in
      guard let self, let app = self.app else { return }
      guard let appearance = change.newValue else { return }
      let scheme: ghostty_color_scheme_e =
        appearance.name.rawValue.lowercased().contains("dark")
          ? GHOSTTY_COLOR_SCHEME_DARK
          : GHOSTTY_COLOR_SCHEME_LIGHT
      ghostty_app_set_color_scheme(app, scheme)
    }

    // Re-push the ghostty config when MisttyConfig.reload() runs.
    NotificationCenter.default.addObserver(
      forName: .misttyConfigDidReload,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.reloadConfig()
      }
    }
  }

  deinit {
    if let app { ghostty_app_free(app) }
    if let config { ghostty_config_free(config) }
    for cfg in retiredConfigs { ghostty_config_free(cfg) }
  }

  func tick() {
    guard let app else { return }
    ghostty_app_tick(app)
  }

  /// Build a fresh `ghostty_config_t` from the current `MisttyConfig`.
  /// Layers, lowest to highest precedence: `GhosttyResolvedConfig.baseLines`,
  /// `~/.config/mistty/ghostty.conf`, then the resolved `config.toml`
  /// overrides. Caller is responsible for the returned config's lifetime —
  /// pass to `ghostty_app_update_config` and retain until the next reload
  /// (or app shutdown).
  private func buildGhosttyConfig(from misttyConfig: MisttyConfig) -> ghostty_config_t? {
    guard let cfg = ghostty_config_new() else {
      print("[GhosttyAppManager] ghostty_config_new failed")
      return nil
    }

    loadConfigLines(GhosttyResolvedConfig.baseLines, into: cfg)

    let misttyConfigPath = MisttyConfig.configURL.deletingLastPathComponent()
      .appendingPathComponent("ghostty.conf").path
    if FileManager.default.fileExists(atPath: misttyConfigPath) {
      misttyConfigPath.withCString { path in
        ghostty_config_load_file(cfg, path)
      }
    }

    loadConfigLines(misttyConfig.ghosttyConfigLines, into: cfg)

    ghostty_config_finalize(cfg)
    return cfg
  }

  private func loadConfigLines(_ lines: [String], into cfg: ghostty_config_t) {
    guard !lines.isEmpty else { return }
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "mistty-ghostty-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString).conf")
    let contents = lines.joined(separator: "\n") + "\n"
    defer { try? FileManager.default.removeItem(at: tempURL) }
    do {
      try contents.write(to: tempURL, atomically: true, encoding: .utf8)
    } catch {
      print("[GhosttyAppManager] dropped \(lines.count) config lines: \(error)")
      return
    }
    tempURL.path.withCString { path in
      ghostty_config_load_file(cfg, path)
    }
  }

  /// Rebuild the layered config (`GhosttyResolvedConfig.baseLines` <
  /// `~/.config/mistty/ghostty.conf` < the resolved `config.toml` overrides)
  /// and push it to ghostty. The previous `ghostty_config_t` is retired and
  /// freed on app shutdown.
  #if DEBUG
    var fixtureBackground: String {
      var color = ghostty_config_color_s()
      guard let config, ghostty_config_get(config, &color, "background", 10) else { return "" }
      return String(format: "%02x%02x%02x", color.r, color.g, color.b)
    }
  #endif

  func clipboardAccess(_ key: GhosttyClipboard.AccessKey) -> String {
    key.value(in: config)
  }

  func applyConfig(to surface: ghostty_surface_t) {
    if let config { ghostty_surface_update_config(surface, config) }
  }

  func reloadConfig() {
    guard let app = self.app else { return }
    guard let newCfg = buildGhosttyConfig(from: MisttyConfig.current) else { return }

    if let old = self.config {
      retiredConfigs.append(old)
    }
    self.config = newCfg
    sharedGhosttyConfig = newCfg
    ghostty_app_update_config(app, newCfg)

    let diagCount = ghostty_config_diagnostics_count(newCfg)
    for i in 0..<diagCount {
      let diag = ghostty_config_get_diagnostic(newCfg, i)
      if let msg = diag.message {
        print("[GhosttyAppManager] reload diagnostic: \(String(cString: msg))")
      }
    }
  }
}
