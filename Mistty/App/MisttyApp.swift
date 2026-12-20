import CoreText
import Foundation
import GhosttyKit
import MisttyShared
import SwiftUI

@main
@MainActor
enum MisttyMain {
  private(set) static var directOwner: SocketOwner?

  static func reportListenerFailure(_ error: Error) {
    let alert = NSAlert()
    alert.messageText = "Mistty CLI is unavailable"
    alert.informativeText = """
      Could not safely use \(DaemonPaths.server.cli). \(error.localizedDescription)
      Quit any other instance and check the socket directory permissions before relaunching. An old socket may need manual removal after verifying the previous app has stopped.
      """
    alert.runModal()
  }

  static func acquireDirectOwner(enabled: Bool, paths: DaemonPaths) throws -> SocketOwner? {
    guard !enabled else { return nil }
    do {
      return try SocketOwner.acquire(paths: paths)
    } catch {
      if (error as? POSIXError)?.code.rawValue == EWOULDBLOCK
        || FileManager.default.fileExists(atPath: paths.gui) {
        return nil
      }
      throw error
    }
  }

  static func main() {
    #if DEBUG || MISTTY_PROFILE
      let fixture = Bundle.main.bundleIdentifier?.hasPrefix("com.mistty.fixture.") == true
      if fixture || DaemonMode.fixtureRoot != nil {
        guard fixture, let root = DaemonMode.fixtureRoot,
          Bundle.main.bundleURL.path.hasPrefix(root + "/")
        else { exit(EX_USAGE) }
        guard DaemonMode.enabled || FileManager.default.fileExists(atPath: DaemonPaths.server.gui)
          || ProcessInfo.processInfo.environment["MISTTY_FIXTURE_DIRECT"] == "1"
        else { exit(EX_USAGE) }
      }
    #endif
    do {
      guard let owner = try acquireDirectOwner(enabled: DaemonMode.enabled, paths: .server) else {
        AppDelegate.runDaemon()
        return
      }
      #if DEBUG
        if fixture, ProcessInfo.processInfo.environment["MISTTY_FIXTURE_DIRECT"] == "1" {
          let listener = IPCListener(service: MisttyIPCService(windowsStore: WindowsStore()))
          try listener.start(owner: owner)
          FileHandle.standardOutput.write(Data("direct \(getpid())\n".utf8))
          Thread.detachNewThread {
            guard readLine() == "quit" else { exit(EX_USAGE) }
            DispatchQueue.main.async {
              listener.stop()
              FileHandle.standardOutput.write(Data("terminated\n".utf8))
              exit(EXIT_SUCCESS)
            }
          }
          withExtendedLifetime(owner) { dispatchMain() }
        }
      #endif
      directOwner = owner
    } catch {
      #if DEBUG || MISTTY_PROFILE
        if fixture { exit(EX_USAGE) }
      #endif
      _ = NSApplication.shared
      reportListenerFailure(error)
      if (error as? POSIXError)?.code == .EADDRINUSE { return }
      let existing = UnixSocket.connect(path: DaemonPaths.server.cli, nonBlocking: true)
      if existing >= 0 {
        close(existing)
        return
      }
    }
    #if DEBUG || MISTTY_PROFILE
      if fixture { exit(EX_USAGE) }
    #endif
    MisttyApp.main()
  }
}

struct MisttyApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
  @State private var windowsStore: WindowsStore
  /// Resolves window-scoped commands to the single focused terminal window
  /// and bridges the legacy mistty* notifications into typed dispatches.
  /// Created in `init()` once `windowsStore` exists.
  @State private var commandRouter: WindowCommandRouter
  @State private var ipcListener: IPCListener?
  // View-layer source of truth for config. Wraps `MisttyConfig.current` (the
  // same cache GhosttyAppManager uses) and refreshes on reload, so the view
  // tree observes one reactive value instead of a snapshot that can drift.
  @State private var configStore = ConfigStore()

  init() {
    // Create both State wrappers from one local store first: the router has
    // no default value and needs the store, and Swift won't let `init` touch
    // `self` (e.g. read `config`) until every stored property is set.
    let store = WindowsStore()
    _windowsStore = State(initialValue: store)
    _commandRouter = State(initialValue: WindowCommandRouter(windowsStore: store))

    // Opt in to AppKit state restoration by default. Without this, macOS 14+
    // defaults to clearing saved state on quit (the OS-level "Close windows
    // when quitting an app" default), which defeats our restoration feature
    // out of the box. Users who explicitly set `NSQuitAlwaysKeepsWindows =
    // NO` in defaults still win — register() only fills in when no value is
    // set by the user or the system.
    UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": true])

    unsetenv("OSC7577_TOKEN")
    _ = GhosttyAppManager.shared
    Self.registerBundledFonts()
    DebugLog.shared.configure(enabled: configStore.config.debugLogging)
    DebugLog.shared.log("restore", "MisttyApp.init")
    appDelegate.windowsStore = _windowsStore.wrappedValue
    appDelegate.observer = StateRestorationObserver(windowsStore: _windowsStore.wrappedValue)
    NotificationService.shared.start(windowsStore: _windowsStore.wrappedValue)
    ClipboardPermissionCoordinator.shared.start(windowsStore: _windowsStore.wrappedValue)
  }

  static func registerBundledFonts() {
    guard
      let url = Bundle.main.url(
        forResource: "SymbolsNerdFontMono-Regular",
        withExtension: "ttf")
    else {
      NSLog("[Mistty] SymbolsNerdFontMono-Regular.ttf missing from bundle")
      return
    }
    var error: Unmanaged<CFError>?
    if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
      let err = error?.takeRetainedValue()
      NSLog("[Mistty] Failed to register bundled Nerd Font: \(String(describing: err))")
    }
  }

  var body: some Scene {
    WindowGroup(id: "terminal") {
      WindowRootView(
        windowsStore: windowsStore, commandRouter: commandRouter, configStore: configStore)
        .applyTopSafeArea(style: configStore.config.ui.titleBarStyle)
        .onAppear {
          if ipcListener == nil, let owner = MisttyMain.directOwner {
            let service = MisttyIPCService(windowsStore: windowsStore)
            let listener = IPCListener(service: service)
            ipcListener = listener
            do { try listener.start(owner: owner) }
            catch { MisttyMain.reportListenerFailure(error) }
          }
          applyTitleBarStyleToWindows()
        }
        .onReceive(NotificationCenter.default.publisher(for: .misttyConfigDidReload)) { _ in
          // Refresh explicitly so the reads below see the new value regardless
          // of observer ordering vs ConfigStore's own .misttyConfigDidReload
          // observer (both fire on this same notification).
          configStore.refresh()
          applyTitleBarStyleToWindows()
          DebugLog.shared.configure(enabled: configStore.config.debugLogging)
        }
        .onReceive(NotificationCenter.default.publisher(for: .misttyReloadConfig)) { _ in
          Self.reloadConfig()
        }
        .onReceive(NotificationCenter.default.publisher(for: .misttyReopenClosedWindow)) { _ in
          guard let _ = windowsStore.reopenMostRecentClosed() else {
            NSSound.beep()
            return
          }
          windowsStore.openWindowAction?(id: "terminal")
        }
    }
    .windowStyle(.hiddenTitleBar)
    .commands {
      MisttyCommands(windowsStore: windowsStore, configStore: configStore)
    }

    Settings {
      SettingsView()
    }
  }

  /// Apply the configured `TitleBarStyle` to every NSWindow. We always
  /// declare `.windowStyle(.hiddenTitleBar)` at the Scene level (SwiftUI
  /// `SceneBuilder` can't branch over window styles) and then adjust the
  /// AppKit windows here to realize each style.
  private func applyTitleBarStyleToWindows() {
    let style = configStore.config.ui.titleBarStyle
    DispatchQueue.main.async {
      for window in NSApplication.shared.windows {
        Self.applyTitleBarStyle(style, to: window)
      }
    }
  }

  static func reloadConfig() {
    do {
      try MisttyConfig.reload()
    } catch {
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "Mistty could not reload config.toml"
      alert.informativeText =
        "\(describeTOMLParseError(error))\n\nFile: \(MisttyConfig.configURL.path)"
      alert.addButton(withTitle: "OK")
      alert.runModal()
    }
  }

  static func applyTitleBarStyle(_ style: TitleBarStyle, to window: NSWindow) {
    switch style {
    case .always:
      // Show a standard title bar: visible title, no transparent
      // titlebar, content does NOT extend under the title bar.
      window.titleVisibility = .visible
      window.titlebarAppearsTransparent = false
      window.styleMask.remove(.fullSizeContentView)
      window.standardWindowButton(.closeButton)?.isHidden = false
      window.standardWindowButton(.miniaturizeButton)?.isHidden = false
      window.standardWindowButton(.zoomButton)?.isHidden = false
    case .hiddenWithLights:
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.styleMask.insert(.fullSizeContentView)
      window.standardWindowButton(.closeButton)?.isHidden = false
      window.standardWindowButton(.miniaturizeButton)?.isHidden = false
      window.standardWindowButton(.zoomButton)?.isHidden = false
    case .hiddenNoLights:
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.styleMask.insert(.fullSizeContentView)
      window.standardWindowButton(.closeButton)?.isHidden = true
      window.standardWindowButton(.miniaturizeButton)?.isHidden = true
      window.standardWindowButton(.zoomButton)?.isHidden = true
    }
  }
}

private struct MisttyCommands: Commands {
  let windowsStore: WindowsStore
  let configStore: ConfigStore

  var body: some Commands {
    let groups = MisttyMenu.groups(configStore.config)
    CommandGroup(after: .toolbar) {
      ForEach(groups.indices, id: \.self) { index in
        Divider()
        ForEach(groups[index], id: \.title) { item in
          let button = Button(item.title) { item.perform(in: windowsStore) }
          if let chord = item.chord {
            let (key, modifiers) = chord.swiftUI()
            button.keyboardShortcut(key, modifiers: modifiers)
          } else {
            button
          }
        }
      }
    }
  }
}

extension View {
  @ViewBuilder
  func applyTopSafeArea(style: TitleBarStyle) -> some View {
    if style.contentExtendsUnderTitleBar {
      self.ignoresSafeArea(.container, edges: .top)
    } else {
      self
    }
  }
}

extension Notification.Name {
  static let misttyNewTab = Notification.Name("misttyNewTab")
  static let misttyNewTabPlain = Notification.Name("misttyNewTabPlain")
  static let misttySplitHorizontal = Notification.Name("misttySplitHorizontal")
  static let misttySplitHorizontalPlain = Notification.Name("misttySplitHorizontalPlain")
  static let misttySplitVertical = Notification.Name("misttySplitVertical")
  static let misttySplitVerticalPlain = Notification.Name("misttySplitVerticalPlain")
  static let misttySessionManager = Notification.Name("misttySessionManager")
  static let misttyNextAttention = Notification.Name("misttyNextAttention")
  static let misttyClosePane = Notification.Name("misttyClosePane")
  static let misttyCloseTab = Notification.Name("misttyCloseTab")
  static let misttyCloseWindow = Notification.Name("misttyCloseWindow")
  static let misttyToggleSidebar = Notification.Name("misttyToggleSidebar")
  static let misttyToggleTabBar = Notification.Name("misttyToggleTabBar")
  static let misttyRenameTab = Notification.Name("misttyRenameTab")
  static let misttyRenameSession = Notification.Name("misttyRenameSession")
  static let misttyReparentSession = Notification.Name("misttyReparentSession")
  static let misttyWindowMode = Notification.Name("misttyWindowMode")
  static let misttyCopyMode = Notification.Name("misttyCopyMode")
  static let misttyYankHints = Notification.Name("misttyYankHints")
  static let misttyYankHintsOpen = Notification.Name("misttyYankHintsOpen")
  static let misttyYankHintsCursor = Notification.Name("misttyYankHintsCursor")
  static let misttyPopupToggle = Notification.Name("misttyPopupToggle")
  static let misttyFocusTabByIndex = Notification.Name("misttyFocusTabByIndex")
  static let misttyFocusSessionByIndex = Notification.Name("misttyFocusSessionByIndex")
  static let misttyNextTab = Notification.Name("misttyNextTab")
  static let misttyPrevTab = Notification.Name("misttyPrevTab")
  static let misttyNextSession = Notification.Name("misttyNextSession")
  static let misttyPrevSession = Notification.Name("misttyPrevSession")
  static let misttyMoveSessionUp = Notification.Name("misttyMoveSessionUp")
  static let misttyMoveSessionDown = Notification.Name("misttyMoveSessionDown")
  static let misttyScrollChanged = Notification.Name("misttyScrollChanged")
  /// Triggered by the View → Reload Config menu item. Handled at the
  /// WindowGroup root in `body`, which calls `MisttyConfig.reload()`.
  static let misttyReloadConfig = Notification.Name("misttyReloadConfig")
  static let misttyReopenClosedWindow = Notification.Name("misttyReopenClosedWindow")
}
