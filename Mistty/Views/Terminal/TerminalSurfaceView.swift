import AppKit
import GhosttyKit
import MisttyShared

final class TerminalSurfaceView: NSView {
  /// When true, skip libghostty surface creation entirely. Snapshot tests
  /// flip this so the embedded terminal doesn't spawn a shell whose
  /// "Last login: <date>" output would make the snapshot non-deterministic.
  nonisolated(unsafe) static var skipSurfaceCreation = false

  nonisolated(unsafe) private(set) var surface: ghostty_surface_t?

  /// Foreground process group of the surface's tty. `-1` when unavailable.
  /// Must be read on the main actor — `surface` is mutated during ghostty
  /// lifecycle callbacks but all Mistty-side consumers are SwiftUI/AppKit.
  @MainActor
  var foregroundPgid: pid_t {
    guard let surface else { return -1 }
    return Self.foregroundPgid(of: surface)
  }

  /// Callable from a libghostty C callback, where `surface` is valid for the
  /// callback's duration. `-1` when unavailable.
  nonisolated static func foregroundPgid(of surface: ghostty_surface_t) -> pid_t {
    let pgid = ghostty_surface_foreground_pid(surface)
    return pgid > 0 ? pid_t(truncatingIfNeeded: pgid) : -1
  }

  /// Read a text range from the surface. The ONLY sanctioned way to read
  /// terminal text — builds the `ghostty_selection_s`, reads, and frees
  /// the C buffer in one place. Returns nil when the surface is gone or
  /// the read fails.
  @MainActor
  func readText(
    startRow: Int, startCol: Int, endRow: Int, endCol: Int,
    rectangle: Bool = false,
    pointTag: ghostty_point_tag_e = GHOSTTY_POINT_VIEWPORT
  ) -> String? {
    guard let surface else { return nil }
    var sel = ghostty_selection_s()
    sel.top_left.tag = pointTag
    sel.top_left.coord = GHOSTTY_POINT_COORD_EXACT
    sel.top_left.x = UInt32(startCol)
    sel.top_left.y = UInt32(startRow)
    sel.bottom_right.tag = pointTag
    sel.bottom_right.coord = GHOSTTY_POINT_COORD_EXACT
    sel.bottom_right.x = UInt32(endCol)
    sel.bottom_right.y = UInt32(endRow)
    sel.rectangle = rectangle
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, sel, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    guard let ptr = text.text else { return nil }
    return String(cString: ptr)
  }

  /// Read one full row (viewport row by default, screen row via pointTag).
  @MainActor
  func readRow(
    _ row: Int, pointTag: ghostty_point_tag_e = GHOSTTY_POINT_VIEWPORT
  ) -> String? {
    guard let surface else { return nil }
    let cols = Int(ghostty_surface_size(surface).columns)
    guard cols > 0 else { return nil }
    return readText(
      startRow: row, startCol: 0, endRow: row, endCol: cols - 1, pointTag: pointTag)
  }

  /// Run a ghostty keybinding action by name (e.g. "scroll_to_bottom",
  /// "scroll_page_lines:5", "scroll_to_row:42"). Centralizes the
  /// binding-action C call so copy-mode orchestration doesn't touch the
  /// surface pointer directly.
  @MainActor
  func runBindingAction(_ action: String) {
    guard let surface else { return }
    if isRemoteSurface, action == "copy_to_clipboard" || action == "copy_to_clipboard:plain" {
      _ = copyRemoteSelection()
      return
    }
    _ = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
  }

  var canReportAgentScroll: Bool {
    guard let surface, ghostty_surface_mouse_captured(surface) else { return false }
    if isRemoteSurface { return pane?.hasForegroundScrollAgent == true }
    let pgid = foregroundPgid
    guard pgid > 0 else { return false }
    let agent: String?
    if let current = pane?.agentLaunch, current.launch.isAlive,
      getpgid(current.launch.pid) == pgid
    {
      agent = current.agent
    } else {
      agent = ForegroundProcessResolver.current(foregroundPgid: pgid)?.executable
    }
    return ForegroundProcessResolver.supportsAgentScroll(agent)
  }

  func reportAgentScroll(rows: Int) -> Bool {
    guard let surface else { return false }
    return ghostty_surface_report_scroll(surface, Int32(clamping: rows))
  }

  /// Freeze the viewport at its current top row (transition .active → .pin)
  /// so streaming output can't scroll a copy-mode selection out from under
  /// the user. Mistty patch `0005-pin-viewport`.
  @MainActor
  func pinViewport() {
    guard let surface else { return }
    ghostty_surface_pin_viewport(surface)
  }

  var onSelect: (() -> Void)?
  var scrollbarState = ScrollbarState()
  var returnToPromptTask: Task<Void, Never>? {
    willSet { returnToPromptTask?.cancel() }
  }

  /// Whether this surface owns its tab's focus. Gates the first-responder
  /// grab in `viewDidMoveToWindow` so that re-mounting a multi-pane session
  /// doesn't hand keyboard input to whichever pane happens to be hosted last.
  /// Plumbed in from SwiftUI via `TerminalSurfaceRepresentable`.
  var isActive: Bool = false

  /// Back-reference to the owning pane (set by MisttyPane).
  weak var pane: MisttyPane?

  /// Stores the working directory path string to keep it alive for the C pointer.
  private var workingDirectoryPath: String?

  /// Stores the command string to keep it alive for the C pointer.
  private var commandString: String?

  /// Stores the initial input string to keep it alive for the C pointer.
  private var initialInputString: String?

  /// Mistty's configured leading content padding, captured at init so
  /// `gridMetrics()` doesn't do disk IO on every frame. Config changes
  /// currently require a restart, so caching is safe.
  private let configuredPaddingX: CGFloat
  private let configuredPaddingY: CGFloat
  private let configuredPaddingBalance: Bool

  /// Token for the screen-change observer. Stored so `deinit` can remove
  /// it via the token. We use the closure-based `addObserver(forName:…)`
  /// form with `[weak self]` instead of the older
  /// `addObserver(self, selector:…)` target-action form, because the
  /// latter (per memory-graph debugging) ends up wrapped in a
  /// `__NSMallocBlock__` that strongly captures the view — which then
  /// keeps the view + its pane + its libghostty surface alive forever
  /// since `deinit` (and its `removeObserver`) never run.
  private var screenChangeObserver: NSObjectProtocol?

  nonisolated let isRemoteSurface: Bool
  private(set) var remote: NativeRemoteSurface?
  var remotePaste: ((Data) -> Void)?
  weak var remoteStore: WindowsStore?

  init(disconnected identity: PaneIdentity) {
    isRemoteSurface = true
    configuredPaddingX = Self.ghosttyDefaultPadding
    configuredPaddingY = Self.ghosttyDefaultPadding
    configuredPaddingBalance = false
    super.init(frame: .zero)
    setAccessibilityLabel("Disconnected pane \(identity.id)")
  }

  init?(
    remoteApp: ghostty_app_t, frame: NSRect, scale: CGFloat, snapshot: SnapshotCut,
    progressive: Bool = false, ui: UIConfig = UIConfig(),
    write: @escaping @MainActor (Data) -> Void, geometry: @escaping @MainActor (GridSize) -> Void
  ) {
    isRemoteSurface = true
    configuredPaddingX = CGFloat(ui.contentPaddingX?.first ?? Int(Self.ghosttyDefaultPadding))
    configuredPaddingY = CGFloat(ui.contentPaddingY?.first ?? Int(Self.ghosttyDefaultPadding))
    configuredPaddingBalance = ui.contentPaddingBalance ?? false
    super.init(frame: frame)
    wantsLayer = true
    var config = ghostty_surface_config_new()
    let context = Unmanaged.passUnretained(self).toOpaque()
    config.platform_tag = GHOSTTY_PLATFORM_MACOS
    config.platform = ghostty_platform_u(macos: .init(nsview: context))
    config.userdata = context
    config.scale_factor = Double(scale)
    config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
    guard let native = NativeRemoteSurface(
      app: remoteApp, config: config, snapshot: snapshot.bytes, progressive: progressive, write: write,
      geometry: { proposal in
        geometry(GridSize(columns: proposal.columns, rows: proposal.rows,
                          pixelWidth: proposal.width_px, pixelHeight: proposal.height_px))
      }
    ) else { return nil }
    observeScreenChanges()
    remote = native
    surface = native.surface
    let grid = ghostty_surface_size(native.surface)
    guard grid.columns == snapshot.size.columns, grid.rows == snapshot.size.rows else { return nil }
  }

  init(
    frame: NSRect,
    paneIdentity: PaneIdentity,
    resumeToken: String? = nil,
    workingDirectory: URL? = nil,
    command: String? = nil,
    initialInput: String? = nil,
    execInitialInput: Bool = true,
    waitAfterCommand: Bool = false
  ) {
    isRemoteSurface = false
    // Use the shared launch-time parse so init doesn't re-read config.toml
    // per pane and stays consistent with the lines sent to libghostty.
    let ui = MisttyConfig.current.ui
    self.configuredPaddingX = CGFloat(ui.contentPaddingX?.first ?? Int(Self.ghosttyDefaultPadding))
    self.configuredPaddingY = CGFloat(ui.contentPaddingY?.first ?? Int(Self.ghosttyDefaultPadding))
    self.configuredPaddingBalance = ui.contentPaddingBalance ?? false

    super.init(frame: frame)
    wantsLayer = true

    observeScreenChanges()

    if Self.skipSurfaceCreation {
      return
    }

    guard let app = GhosttyAppManager.shared.app else {
      print("[TerminalSurfaceView] No ghostty app available")
      return
    }

    var cfg = ghostty_surface_config_new()
    cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
    cfg.platform = ghostty_platform_u(
      macos: ghostty_platform_macos_s(
        nsview: Unmanaged.passUnretained(self).toOpaque()
      )
    )
    cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
    cfg.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
    cfg.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
    // Requires the Mistty patch that removes ghostty's unconditional
    // `wait-after-command = true` when `cfg.command` is set. Without the
    // patch this flag is effectively ignored (always true for command panes).
    cfg.wait_after_command = waitAfterCommand

    // Set working directory for the shell
    if let dir = workingDirectory {
      workingDirectoryPath = dir.path
    }

    // Store command string
    self.commandString = command

    let mode: LaunchRequest.InputMode = execInitialInput ? .exec : .shell
    self.initialInputString = mode.initialInput(initialInput)

    // Bridge an optional String to an optional C pointer that stays alive
    // for the duration of `body`. Collapses the 2^3 presence-combination
    // pyramid that previously enumerated every optional-field combination
    // with its own ghostty_surface_new call.
    func withOptionalCString(
      _ string: String?, _ body: (UnsafePointer<CChar>?) -> Void
    ) {
      if let string {
        string.withCString { body($0) }
      } else {
        body(nil)
      }
    }

    // Both C pointers from withCString are only valid inside the closure,
    // so we nest them to ensure they're alive when ghostty_surface_new is called.
    func createSurface(_ cfg: inout ghostty_surface_config_s) {
      withOptionalCString(workingDirectoryPath) { dirPtr in
        if dirPtr != nil { cfg.working_directory = dirPtr }
        withOptionalCString(commandString) { cmdPtr in
          if cmdPtr != nil { cfg.command = cmdPtr }
          withOptionalCString(initialInputString) { inputPtr in
            if inputPtr != nil { cfg.initial_input = inputPtr }
            surface = ghostty_surface_new(app, &cfg)
          }
        }
      }
    }

    // Expose this Mistty instance's CLI socket to every spawned shell so
    // `mistty-cli` from inside a pane always talks back to this app, even
    // when both dev and release builds are running concurrently.
    var environment = MisttyConfig.current.integrations.environment(
      pane: paneIdentity, socket: MisttyIPC.serverSocketPath, resources: Bundle.main.resourceURL,
      executableDirectory: Bundle.main.executableURL?.deletingLastPathComponent().path,
      inherited: ProcessInfo.processInfo.environment)
    if let resumeToken {
      environment["OSC7577_TOKEN"] = resumeToken
    }

    var strings: [CChar] = []
    let offsets = environment.map { key, value in
      let keyOffset = strings.count
      strings.append(contentsOf: key.utf8CString)
      let valueOffset = strings.count
      strings.append(contentsOf: value.utf8CString)
      return (key: keyOffset, value: valueOffset)
    }
    strings.withUnsafeBufferPointer { buffer in
      guard let start = buffer.baseAddress else { return }
      var envVars = offsets.map {
        ghostty_env_var_s(key: start.advanced(by: $0.key), value: start.advanced(by: $0.value))
      }
      envVars.withUnsafeMutableBufferPointer { vars in
        cfg.env_vars = vars.baseAddress
        cfg.env_var_count = vars.count
        createSurface(&cfg)
      }
    }

    if surface == nil {
      print("[TerminalSurfaceView] ghostty_surface_new failed")
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Not implemented") }

  /// `isolated` so we can touch the `@MainActor`-isolated
  /// `screenChangeObserver` property — strict concurrency rejects access
  /// from the default nonisolated deinit. NSView instances are always
  /// allocated + freed on the main thread, so the isolation is real.
  isolated deinit {
    if let screenChangeObserver {
      NotificationCenter.default.removeObserver(screenChangeObserver)
    }
    releaseSurface()
  }

  private func releaseSurface() {
    guard let surface else { return }
    self.surface = nil
    if remote != nil {
      remotePaste = nil
      remote = nil
    } else {
      ghostty_surface_free(surface)
    }
  }

  /// Release the heavy libghostty surface (renderer + io threads +
  /// IOSurface textures) eagerly, without waiting for the NSView itself
  /// to deinit. Necessary because SwiftUI's view-tree cache (via the
  /// `_commonAwake` AppKit notification observer chain + SidebarTabRow's
  /// `@Bindable tab` retention) can keep `MisttyPane` + `TerminalSurfaceView`
  /// instances alive past `closePane`. Releasing the surface here drops
  /// the multi-MB-per-pane resources that drove the 9GB / 17-day
  /// scenario, even when the Swift object graph stays leaked. Idempotent.
  func tearDownSurface() {
    returnToPromptTask = nil
    releaseSurface()
    removeFromSuperview()
  }

  var scrolledViewport: String? {
    let sb = scrollbarState
    guard sb.total > sb.len, sb.offset < sb.total - sb.len,
          let grid = viewportGridSize() else { return nil }
    return readText(startRow: 0, startCol: 0, endRow: grid.rows - 1, endCol: grid.cols - 1)
  }

  // MARK: - Responder

  override var acceptsFirstResponder: Bool {
    guard isRemoteSurface else { return true }
    guard remote != nil else { return false }
    guard let pane else { return true }
    guard let window, let remoteStore, remoteStore.replica?.isReady == true,
          pane.surfaceViewIfLoaded === self else { return false }
    return remoteStore.trackedNSWindows.first { $0.window === window }?.state?.terminalInputPane === pane
  }

  func focusIfActive() {
    guard let window, isRemoteSurface ? acceptsFirstResponder : isActive,
          !AttentionFocus.hasTextResponder(in: window) else { return }
    window.makeFirstResponder(self)
  }

  var acceptsKeyboardInput: Bool {
    !isRemoteSurface || (acceptsFirstResponder && window?.firstResponder === self)
  }

  override func becomeFirstResponder() -> Bool {
    guard acceptsFirstResponder else { return false }
    if let surface { ghostty_surface_set_focus(surface, true) }
    NotificationCenter.default.post(name: AttentionFocus.terminalFocusChanged, object: self)
    return true
  }

  override func resignFirstResponder() -> Bool {
    returnToPromptTask = nil
    if isRemoteSurface { unmarkText() }
    if let surface { ghostty_surface_set_focus(surface, false) }
    NotificationCenter.default.post(name: AttentionFocus.terminalFocusChanged, object: self)
    return true
  }

  // MARK: - Grid Metrics

  struct GridMetrics {
    var cellWidth: CGFloat
    var cellHeight: CGFloat
    var offsetX: CGFloat
    var offsetY: CGFloat
  }

  /// Ghostty's default padding when `window-padding-x/y` isn't set.
  private static let ghosttyDefaultPadding: CGFloat = 2.0

  /// Leading padding inside the surface, in points — i.e. the offset of the
  /// grid's top-left from `(0, 0)`. Matches what ghostty does based on
  /// Mistty's configured `window-padding-x/y` values, plus half the leftover
  /// pixels when `window-padding-balance` is on.
  private func leadingPadding(surfaceSize: ghostty_surface_size_s, scale: CGFloat)
    -> (x: CGFloat, y: CGFloat)
  {
    if configuredPaddingBalance {
      let gridWidth = CGFloat(surfaceSize.cell_width_px) * CGFloat(surfaceSize.columns) / scale
      let gridHeight = CGFloat(surfaceSize.cell_height_px) * CGFloat(surfaceSize.rows) / scale
      return (
        max(0, bounds.width - gridWidth) / 2,
        max(0, bounds.height - gridHeight) / 2
      )
    }
    return (configuredPaddingX, configuredPaddingY)
  }

  /// Returns cell dimensions in points and the grid's top-left offset within the view.
  func gridMetrics() -> GridMetrics? {
    guard let surface else { return nil }
    let size = ghostty_surface_size(surface)
    guard size.cell_width_px > 0, size.cell_height_px > 0 else { return nil }
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    let cellW = CGFloat(size.cell_width_px) / scale
    let cellH = CGFloat(size.cell_height_px) / scale
    let (padX, padY) = leadingPadding(surfaceSize: size, scale: scale)
    return GridMetrics(cellWidth: cellW, cellHeight: cellH, offsetX: padX, offsetY: padY)
  }

  /// Returns the terminal cursor position as (row, col) in grid coordinates.
  func cursorPosition() -> (row: Int, col: Int)? {
    guard let surface else { return nil }
    var x: Double = 0
    var y: Double = 0
    var w: Double = 0
    var h: Double = 0
    ghostty_surface_ime_point(surface, &x, &y, &w, &h)
    guard let metrics = gridMetrics() else { return nil }
    // ime_point returns point coordinates (not pixels).
    // y points to the bottom of the cursor cell, so subtract one cell height.
    let col = Int((CGFloat(x) - metrics.offsetX) / metrics.cellWidth)
    let row = Int((CGFloat(y) - metrics.offsetY - metrics.cellHeight) / metrics.cellHeight)
    let size = ghostty_surface_size(surface)
    return (row: max(0, min(row, Int(size.rows) - 1)), col: max(0, min(col, Int(size.columns) - 1)))
  }

  /// Returns the viewport size in cells. Useful for callers that need to
  /// position UI relative to grid dimensions (e.g. cursor-dodging toasts).
  func viewportGridSize() -> (rows: Int, cols: Int)? {
    guard let surface else { return nil }
    let size = ghostty_surface_size(surface)
    guard size.rows > 0, size.columns > 0 else { return nil }
    return (rows: Int(size.rows), cols: Int(size.columns))
  }

  // MARK: - Layout

  private func observeScreenChanges() {
    // Catch screen changes that don't fire `viewDidChangeBackingProperties`.
    // AppKit can miss the latter on sleep/wake with a display swap, or when a
    // window migrates between monitors with the same point dimensions but a
    // different backing scale. See ghostty-org/ghostty#2731. The handler
    // re-runs the backing-properties path which is what actually pushes the
    // new scale to libghostty and the CA layer.
    //
    // `[weak self]` is load-bearing — the older `addObserver(self, selector:…)`
    // form pinned the view strongly, kept the pane alive, kept the libghostty
    // surface (renderer thread + IOSurfaces) alive forever.
    screenChangeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeScreenNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      // Extract the `NSWindow` here (where `note` is in scope) — `Notification`
      // isn't `Sendable`, so we can't smuggle it into the main-actor hop.
      let object = note.object as? NSWindow
      MainActor.assumeIsolated {
        guard let self, let window = self.window, object == window else { return }
        DispatchQueue.main.async { [weak self] in
          self?.viewDidChangeBackingProperties()
        }
      }
    }
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    guard let surface, let window else { return }
    let scale = window.backingScaleFactor
    let w = UInt32(newSize.width * scale)
    let h = UInt32(newSize.height * scale)
    ghostty_surface_set_size(surface, w, h)
    ghostty_surface_set_content_scale(surface, Double(scale), Double(scale))
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    NotificationCenter.default.post(name: AttentionFocus.terminalFocusChanged, object: self)
    guard window != nil else { return }
    setFrameSize(frame.size)
    focusIfActive()
    // Register drag types only once the view is attached to a window.
    // Calling this from `init` deadlocks unit tests by waking AppKit's
    // global pasteboard / drag machinery before the test runloop is ready;
    // doing it here defers it until the surface is actually live.
    if !isRemoteSurface || (pane != nil && remote != nil && DaemonMode.fixtureRoot == nil) {
      registerForDraggedTypes(Self.acceptedDragTypes)
    }
  }

  /// Propagate system light/dark switches to libghostty. The app-level
  /// `ghostty_app_set_color_scheme` only bumps the app's conditional state —
  /// existing surfaces keep their own `config_conditional_state`, so without
  /// this call dual themes like `theme = light:X,dark:Y` stay stuck on
  /// whichever variant was active when the surface was created.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    guard let surface else { return }
    let scheme: ghostty_color_scheme_e =
      effectiveAppearance.name.rawValue.lowercased().contains("dark")
        ? GHOSTTY_COLOR_SCHEME_DARK
        : GHOSTTY_COLOR_SCHEME_LIGHT
    ghostty_surface_set_color_scheme(surface, scheme)
  }

  /// Push new backing scale to libghostty when the view's display changes
  /// (plug/unplug a monitor, move the window to a different screen). Without
  /// this, the surface keeps the scale it was created with — so a Retina-born
  /// surface that later lands on a @1x display renders at half size, and
  /// vice versa. `setFrameSize` already handles size-driven updates, but
  /// screen moves with identical point dimensions don't resize.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    guard let window else { return }
    let scale = window.backingScaleFactor

    // Sync the CA layer's contentsScale to the new backing scale. Without
    // this, the compositor scales the libghostty-rendered Metal contents on
    // top of our own scaling, producing wrong-sized / blurry output after a
    // display change (most visibly after sleep+monitor-unplug). Per Apple's
    // HiDPI guidelines we wrap it in a CATransaction with actions disabled
    // so AppKit doesn't animate the resulting layer-scale jump.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contentsScale = scale
    CATransaction.commit()

    guard let surface else { return }
    let w = UInt32(bounds.width * scale)
    let h = UInt32(bounds.height * scale)
    ghostty_surface_set_size(surface, w, h)
    ghostty_surface_set_content_scale(surface, Double(scale), Double(scale))
    guard remote == nil else { return }
    DebugLog.shared.log(
      "scale",
      "viewDidChangeBackingProperties: scale=\(scale) size=\(w)x\(h)px bounds=\(bounds.size)"
    )
  }

  // MARK: - Keyboard Input

  /// Text accumulated from `interpretKeyEvents → insertText` during a keyDown.
  /// `nil` when we're outside a keyDown — NSTextInputClient callbacks use this
  /// to decide whether to defer state sync (in-flight keyDown) or apply it
  /// immediately (input method panel, script events, etc.).
  private var keyTextAccumulator: [String]?

  /// IME preedit ("marked text") — populated by `setMarkedText`, pushed to
  /// libghostty via `ghostty_surface_preedit` so the terminal renders the
  /// in-progress composition inline under the cursor.
  private var markedText = NSMutableAttributedString()

  /// Intercepts key-equivalents AppKit would normally route past `keyDown`.
  /// Most Cmd-keys are handled by Mistty's menu/SwiftUI shortcuts — return
  /// false to let the responder chain take them. We only synthesise keyDown
  /// for events AppKit would otherwise swallow:
  ///   - `C-Return`: macOS binds Control+Return as a "context menu" equivalent
  ///     on some views, so reach past that to the terminal.
  ///   - `C-/`: AppKit emits its own NSBeep *before* keyDown fires; remap
  ///     to `C-_` (terminals use this for vim/readline undo).
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown else { return false }
    guard acceptsKeyboardInput, window?.firstResponder === self else { return false }

    let equivalent: String
    switch event.charactersIgnoringModifiers {
    case "\r":
      if !event.modifierFlags.contains(.control) { return false }
      equivalent = "\r"
    case "/":
      // Require plain Ctrl (no shift/cmd/opt) — otherwise let chord through.
      if !event.modifierFlags.contains(.control)
        || !event.modifierFlags.isDisjoint(with: [.shift, .command, .option])
      {
        return false
      }
      equivalent = "_"
    default:
      return false
    }

    guard
      let final = NSEvent.keyEvent(
        with: .keyDown,
        location: event.locationInWindow,
        modifierFlags: event.modifierFlags,
        timestamp: event.timestamp,
        windowNumber: event.windowNumber,
        context: nil,
        characters: equivalent,
        charactersIgnoringModifiers: equivalent,
        isARepeat: event.isARepeat,
        keyCode: event.keyCode)
    else { return false }

    keyDown(with: final)
    return true
  }

  static let pasteboard: NSPasteboard = {
    #if DEBUG
      if DaemonMode.fixtureRoot != nil { return .withUniqueName() }
    #endif
    return .general
  }()

  private func copyRemoteSelection() -> Bool {
    guard let remote else { return false }
    return remote.copySelection { text in
      Self.pasteboard.clearContents()
      Self.pasteboard.setString(text, forType: .string)
    }
  }

  @objc func copy(_ sender: Any?) {
    runBindingAction("copy_to_clipboard")
  }

  @objc func paste(_ sender: Any?) {
    guard acceptsKeyboardInput else { return }
    runBindingAction("paste_from_clipboard")
  }

  override func selectAll(_ sender: Any?) {
    runBindingAction("select_all")
  }

  override func keyDown(with event: NSEvent) {
    returnToPromptTask = nil
    guard acceptsKeyboardInput, surface != nil else { return }
    if isRemoteSurface, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
       event.charactersIgnoringModifiers == "c", copyRemoteSelection() { return }

    let action: ghostty_input_action_e =
      event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS

    // Snapshot composition state before interpretKeyEvents so we can tell
    // whether this keystroke just cancelled an in-progress compose. If it did,
    // the compose was the consumer (e.g. Japanese backspace) and the shell
    // must NOT receive the key.
    let markedTextBefore = markedText.length > 0

    // Translate mods for text interpretation (e.g. macos-option-as-alt strips
    // option before AppKit resolves characters, so Option+1 → "1" instead of
    // "¡" — letting us pass the real event (with Option still set) to ghostty
    // for ESC-prefix encoding). The original event still drives key encoding.
    let translationEvent = translationEvent(for: event)

    keyTextAccumulator = []
    interpretKeyEvents([translationEvent])
    let accumulated = keyTextAccumulator ?? []
    keyTextAccumulator = nil

    // Sync preedit to libghostty before the key event so the terminal grid is
    // consistent if an action is bound to the event.
    syncPreedit(clearIfNeeded: markedTextBefore)

    if !accumulated.isEmpty {
      // Composed text or plain insertion — send each chunk with composing=false.
      for text in accumulated {
        sendKeyEvent(
          action: action, event: event, translationMods: translationEvent.modifierFlags,
          text: text, composing: false)
      }
    } else {
      // No text produced. `composing` is true when we're mid-composition OR
      // when this keystroke just cleared one — the latter prevents the shell
      // from seeing the canceling key.
      let composing = markedText.length > 0 || markedTextBefore
      sendKeyEvent(
        action: action, event: event, translationMods: translationEvent.modifierFlags,
        text: nil, composing: composing)
    }
  }

  override func keyUp(with event: NSEvent) {
    sendKeyEvent(
      action: GHOSTTY_ACTION_RELEASE, event: event, translationMods: nil, text: nil,
      composing: false)
  }

  private func sendKeyEvent(
    action: ghostty_input_action_e, event: NSEvent,
    translationMods: NSEvent.ModifierFlags?, text: String?, composing: Bool
  ) {
    guard acceptsKeyboardInput, let surface else { return }
    var key = buildKeyEvent(action: action, event: event, translationMods: translationMods)
    key.composing = composing
    // Only forward printable text — control chars and PUA (function keys)
    // are encoded by libghostty itself.
    if let text, !text.isEmpty, let first = text.utf8.first, first >= 0x20 {
      text.withCString { ptr in
        key.text = ptr
        _ = ghostty_surface_key(surface, key)
      }
    } else {
      _ = ghostty_surface_key(surface, key)
    }
  }

  /// Returns an event to feed `interpretKeyEvents` for AppKit text translation.
  /// Strips modifiers that the user's config wants ghostty to handle (e.g.
  /// option-as-alt) so AppKit resolves the raw key. When no translation is
  /// needed the original event is returned — important because AppKit's IME
  /// plumbing (Korean, dead keys) relies on event object identity.
  private func translationEvent(for event: NSEvent) -> NSEvent {
    guard let surface else { return event }
    let translated = ghostty_surface_key_translation_mods(
      surface, ghosttyMods(event.modifierFlags))
    let translatedFlags = nsFlags(fromGhosttyMods: translated)

    // Preserve non-modifier bits (device side flags, dead-key state markers)
    // and rewrite only the four standard modifiers.
    var newFlags = event.modifierFlags
    for flag: NSEvent.ModifierFlags in [.shift, .control, .option, .command] {
      if translatedFlags.contains(flag) {
        newFlags.insert(flag)
      } else {
        newFlags.remove(flag)
      }
    }

    if newFlags == event.modifierFlags { return event }

    return NSEvent.keyEvent(
      with: event.type,
      location: event.locationInWindow,
      modifierFlags: newFlags,
      timestamp: event.timestamp,
      windowNumber: event.windowNumber,
      context: nil,
      characters: event.characters(byApplyingModifiers: newFlags) ?? "",
      charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
      isARepeat: event.isARepeat,
      keyCode: event.keyCode
    ) ?? event
  }

  private func nsFlags(fromGhosttyMods mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
    var flags = NSEvent.ModifierFlags(rawValue: 0)
    if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
    if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
    if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
    if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
    return flags
  }

  private func syncPreedit(clearIfNeeded: Bool) {
    guard let surface else { return }
    if markedText.length > 0 {
      let str = markedText.string
      let bytes = str.utf8CString.count
      guard bytes > 1 else { return }
      str.withCString { ptr in
        ghostty_surface_preedit(surface, ptr, UInt(bytes - 1))
      }
    } else if clearIfNeeded {
      ghostty_surface_preedit(surface, nil, 0)
    }
  }

  override func flagsChanged(with event: NSEvent) {
    guard acceptsKeyboardInput, let surface else { return }

    let mod: UInt32
    switch event.keyCode {
    case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
    case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
    case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
    case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
    case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
    default: return
    }

    // Don't send modifier events during IME composition — a stray shift while
    // composing Korean/Japanese would otherwise leak mid-composition state.
    if markedText.length > 0 { return }

    // If the modifier bit is set, we still need to figure out if THIS event
    // is a press (the specific side that fired) or a release (user let go of
    // this side while the other side is still held). Device masks tell us
    // which physical key produced the event.
    var action = GHOSTTY_ACTION_RELEASE
    if ghosttyMods(event.modifierFlags).rawValue & mod != 0 {
      let raw = event.modifierFlags.rawValue
      let sidePressed: Bool
      switch event.keyCode {
      case 0x3C: sidePressed = raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0
      case 0x3E: sidePressed = raw & UInt(NX_DEVICERCTLKEYMASK) != 0
      case 0x3D: sidePressed = raw & UInt(NX_DEVICERALTKEYMASK) != 0
      case 0x36: sidePressed = raw & UInt(NX_DEVICERCMDKEYMASK) != 0
      default: sidePressed = true  // left-side and caps: no separate mask
      }
      if sidePressed { action = GHOSTTY_ACTION_PRESS }
    }

    let keyEvent = buildKeyEvent(action: action, event: event)
    _ = ghostty_surface_key(surface, keyEvent)
  }

  private func buildKeyEvent(
    action: ghostty_input_action_e, event: NSEvent,
    translationMods: NSEvent.ModifierFlags? = nil
  ) -> ghostty_input_key_s {
    var key = ghostty_input_key_s()
    key.action = action
    key.keycode = UInt32(event.keyCode)
    key.mods = ghosttyMods(event.modifierFlags)
    // Heuristic: control and command never contribute to text translation;
    // everything else does. When option-as-alt is on, libghostty strips option
    // from `translationMods` before AppKit resolves text, so option must NOT
    // appear in consumed_mods (otherwise ghostty treats option as already
    // "consumed" and skips the ESC-prefix encoding vim expects).
    // Without this, kitty keyboard protocol also re-emits shift as a separate
    // modifier, which some TUIs (e.g. Claude Code) decode as lowercase.
    let modsForConsumption = translationMods ?? event.modifierFlags
    key.consumed_mods = ghosttyMods(modsForConsumption.subtracting([.control, .command]))
    key.text = nil
    key.composing = false

    // Unshifted codepoint
    key.unshifted_codepoint = 0
    if event.type == .keyDown || event.type == .keyUp {
      if let chars = event.characters(byApplyingModifiers: []),
        let codepoint = chars.unicodeScalars.first
      {
        key.unshifted_codepoint = codepoint.value
      }
    }

    return key
  }

  // MARK: - Mouse Input

  override func mouseDown(with event: NSEvent) {
    returnToPromptTask = nil
    onSelect?()
    NotificationCenter.default.post(name: AttentionFocus.terminalFocusChanged, object: self)
    guard let surface else { return }
    let point = convert(event.locationInWindow, from: nil)
    ghostty_surface_mouse_pos(
      surface, Double(point.x), Double(frame.height - point.y), ghosttyMods(event.modifierFlags))
    _ = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, ghosttyMods(event.modifierFlags))
  }

  override func mouseUp(with event: NSEvent) {
    guard let surface else { return }
    let point = convert(event.locationInWindow, from: nil)
    ghostty_surface_mouse_pos(
      surface, Double(point.x), Double(frame.height - point.y), ghosttyMods(event.modifierFlags))
    _ = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, ghosttyMods(event.modifierFlags))
  }

  override func mouseMoved(with event: NSEvent) {
    guard let surface else { return }
    let point = convert(event.locationInWindow, from: nil)
    ghostty_surface_mouse_pos(
      surface, Double(point.x), Double(frame.height - point.y), ghosttyMods(event.modifierFlags))
  }

  override func mouseDragged(with event: NSEvent) {
    mouseMoved(with: event)
  }

  override func scrollWheel(with event: NSEvent) {
    returnToPromptTask = nil
    guard let surface else { return }

    var x = event.scrollingDeltaX
    var y = event.scrollingDeltaY
    let precision = event.hasPreciseScrollingDeltas
    if precision {
      let mult = pane != nil ? MisttyConfig.current.scrollMultiplier : 1
      x *= mult
      y *= mult
    }

    var mods: Int32 = precision ? 1 : 0
    let momentum: ghostty_input_mouse_momentum_e = switch event.momentumPhase {
    case .began: GHOSTTY_MOUSE_MOMENTUM_BEGAN
    case .stationary: GHOSTTY_MOUSE_MOMENTUM_STATIONARY
    case .changed: GHOSTTY_MOUSE_MOMENTUM_CHANGED
    case .ended: GHOSTTY_MOUSE_MOMENTUM_ENDED
    case .cancelled: GHOSTTY_MOUSE_MOMENTUM_CANCELLED
    case .mayBegin: GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN
    default: GHOSTTY_MOUSE_MOMENTUM_NONE
    }
    mods |= Int32(momentum.rawValue) << 1

    ghostty_surface_mouse_scroll(surface, x, y, mods)
  }

  private func ghosttyMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
    var raw: UInt32 = 0
    if flags.contains(.shift) { raw |= GHOSTTY_MODS_SHIFT.rawValue }
    if flags.contains(.control) { raw |= GHOSTTY_MODS_CTRL.rawValue }
    if flags.contains(.option) { raw |= GHOSTTY_MODS_ALT.rawValue }
    if flags.contains(.command) { raw |= GHOSTTY_MODS_SUPER.rawValue }
    if flags.contains(.capsLock) { raw |= GHOSTTY_MODS_CAPS.rawValue }
    return ghostty_input_mods_e(rawValue: raw)
  }
}

// MARK: - NSTextInputClient

extension TerminalSurfaceView: @preconcurrency NSTextInputClient {
  func insertText(_ string: Any, replacementRange: NSRange) {
    guard acceptsKeyboardInput else { return }
    let str: String
    if let s = string as? String {
      str = s
    } else if let attrStr = string as? NSAttributedString {
      str = attrStr.string
    } else {
      str = String(describing: string)
    }

    // insertText terminates any active composition.
    unmarkText()

    if keyTextAccumulator != nil {
      // In-flight keyDown: defer to sendKeyEvent so text rides the key event.
      keyTextAccumulator?.append(str)
      return
    }

    // Out-of-band text (e.g. from an IME panel) — send directly.
    guard let surface else { return }
    str.withCString { ptr in
      ghostty_surface_text(surface, ptr, UInt(str.utf8.count))
    }
  }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    guard acceptsKeyboardInput else { return }
    switch string {
    case let v as NSAttributedString:
      markedText = NSMutableAttributedString(attributedString: v)
    case let v as String:
      markedText = NSMutableAttributedString(string: v)
    default:
      return
    }
    // Outside a keyDown, no one else will push preedit for us.
    if keyTextAccumulator == nil {
      syncPreedit(clearIfNeeded: true)
    }
  }

  func unmarkText() {
    if markedText.length > 0 {
      markedText.mutableString.setString("")
      syncPreedit(clearIfNeeded: true)
    }
  }

  func selectedRange() -> NSRange {
    NSRange(location: NSNotFound, length: 0)
  }

  func markedRange() -> NSRange {
    markedText.length > 0
      ? NSRange(location: 0, length: markedText.length)
      : NSRange(location: NSNotFound, length: 0)
  }

  func hasMarkedText() -> Bool { markedText.length > 0 }

  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
    -> NSAttributedString?
  {
    nil
  }

  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

  /// Swallow unhandled key commands (escape, arrows, backspace, etc.) so the
  /// default NSResponder chain doesn't bubble them up to NSApp and trigger
  /// NSBeep. The key event itself still reaches ghostty via keyDown.
  override func doCommand(by selector: Selector) {
    // Intentionally empty.
  }

  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    guard let surface else { return .zero }
    var x: Double = 0
    var y: Double = 0
    var w: Double = 0
    var h: Double = 0
    ghostty_surface_ime_point(surface, &x, &y, &w, &h)
    let viewPoint = NSPoint(x: x, y: frame.height - y)
    guard let window else { return NSRect(origin: viewPoint, size: NSSize(width: w, height: h)) }
    let windowPoint = convert(viewPoint, to: nil)
    let screenPoint = window.convertPoint(toScreen: windowPoint)
    return NSRect(origin: screenPoint, size: NSSize(width: w, height: h))
  }

  func characterIndex(for point: NSPoint) -> Int { 0 }
}

// MARK: - Drag & Drop

extension TerminalSurfaceView {
  static let acceptedDragTypes: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string]

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard acceptsKeyboardInput else { return [] }
    let types = sender.draggingPasteboard.types ?? []
    return types.contains(where: { Self.acceptedDragTypes.contains($0) }) ? .copy : []
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard acceptsKeyboardInput else { return false }
    let pb = sender.draggingPasteboard

    // File URLs from Finder, mail, etc. POSIX-quote each path and join with
    // spaces so multiple drops appear as separate argv tokens.
    if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
      let fileURLs = urls.filter { $0.isFileURL }
      if !fileURLs.isEmpty {
        let text = fileURLs.map { Self.posixQuote($0.path) }.joined(separator: " ")
        sendText(text)
        return true
      }
      // Non-file URLs (http://, mailto://, etc.) — paste the full URL string.
      let text = urls.map { Self.posixQuote($0.absoluteString) }.joined(separator: " ")
      sendText(text)
      return true
    }

    if let str = pb.string(forType: .string) {
      sendText(str)
      return true
    }

    return false
  }

  func sendText(_ str: String) {
    guard acceptsKeyboardInput, let surface else { return }
    if isRemoteSurface {
      remotePaste?(Data(str.utf8))
      return
    }
    str.withCString { ptr in
      ghostty_surface_text(surface, ptr, UInt(str.utf8.count))
    }
  }

  private static func posixQuote(_ s: String) -> String {
    if !s.isEmpty, s.allSatisfy(isSafeShellChar) { return s }
    let escaped = s.replacingOccurrences(of: "'", with: #"'\''"#)
    return "'\(escaped)'"
  }

  private static func isSafeShellChar(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || "_-./:@,+=".contains(c)
  }
}

extension TerminalSurfaceView: NSMenuItemValidation {
  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(paste(_:)) { return acceptsKeyboardInput }
    guard menuItem.action == #selector(copy(_:)) else { return true }
    guard let surface else { return false }
    return ghostty_surface_has_selection(surface)
  }
}
