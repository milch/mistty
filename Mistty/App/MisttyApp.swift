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

  static func main() {
    if CommandLine.arguments.contains("--daemon-proof") {
      #if DEBUG
        ProofWindow.run()
        return
      #else
        exit(EX_USAGE)
      #endif
    }
    #if DEBUG
      let fixture = Bundle.main.bundleIdentifier?.hasPrefix("com.mistty.fixture.") == true
      if fixture || DaemonMode.fixtureRoot != nil {
        guard fixture, let root = DaemonMode.fixtureRoot,
          Bundle.main.bundleURL.path.hasPrefix(root + "/")
        else { exit(EX_USAGE) }
        AppDelegate.runDaemon()
        return
      }
    #endif
    if DaemonMode.enabled {
      _ = NSApplication.shared
      let alert = NSAlert()
      alert.messageText = "Daemon windows are in development"
      alert.informativeText = "Use mistty-cli for headless sessions. To use direct windows, disable daemon mode after ending any daemon sessions."
      alert.runModal()
      return
    }
    do {
      directOwner = try SocketOwner.acquire(paths: .server)
    } catch {
      _ = NSApplication.shared
      reportListenerFailure(error)
      let existing = UnixSocket.connect(path: DaemonPaths.server.cli, nonBlocking: true)
      if existing >= 0 {
        close(existing)
        return
      }
      if (error as? POSIXError)?.code.rawValue == EWOULDBLOCK
        || FileManager.default.fileExists(atPath: DaemonPaths.server.gui) {
        return
      }
    }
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

  private static func registerBundledFonts() {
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
      CommandGroup(after: .toolbar) {
        Divider()

        menuButton(.toggleSidebar, "Toggle Sidebar")
        menuButton(.toggleTabBar, "Toggle Tab Bar")
        menuButton(.reloadConfig, "Reload Config")
        menuButton(.newTab, "New Tab")
        menuButton(.newTabPlain, "New Tab (Plain)")
        menuButton(.splitHorizontal, "Split Pane Horizontally")
        menuButton(.splitHorizontalPlain, "Split Pane Horizontally (Plain)")
        menuButton(.splitVertical, "Split Pane Vertically")
        menuButton(.splitVerticalPlain, "Split Pane Vertically (Plain)")
        menuButton(.sessionManager, "Session Manager")
        menuButton(.nextAttention, "Review Attention")

        Divider()

        closeMenuButton(.closePane, "Close Pane")
        closeMenuButton(.closeTab, "Close Tab")
        closeMenuButton(.closeWindow, "Close Window")
        menuButton(.reopenClosedWindow, "Reopen Closed Window")
        menuButton(.windowMode, "Window Mode")
        menuButton(.copyMode, "Copy Mode")
        menuButton(.yankHints, "Yank Hints (Copy)")
        menuButton(.yankHintsOpen, "Yank Hints (Open)")
        menuButton(.yankHintsCursor, "Yank Hints (Cursor)")

        Divider()

        menuButton(.renameTab, "Rename Tab")
        menuButton(.renameSession, "Rename Session")
        menuButton(.reparentSession, "Change Session Directory…")

        Divider()

        ForEach(1...9, id: \.self) { index in
          Button("Focus Tab \(index)") {
            NotificationCenter.default.post(
              name: .misttyFocusTabByIndex,
              object: nil,
              userInfo: ["index": index - 1]
            )
          }
          .keyboardShortcut(
            KeyEquivalent(Character("\(index)")),
            modifiers: configStore.config.shortcuts.tabIndexModifier.swiftUIModifiers)
        }

        ForEach(1...9, id: \.self) { index in
          Button("Focus Session \(index)") {
            NotificationCenter.default.post(
              name: .misttyFocusSessionByIndex,
              object: nil,
              userInfo: ["index": index - 1]
            )
          }
          .keyboardShortcut(
            KeyEquivalent(Character("\(index)")),
            modifiers: configStore.config.shortcuts.sessionIndexModifier.swiftUIModifiers)
        }

        menuButton(.nextTab, "Next Tab")
        menuButton(.prevTab, "Previous Tab")
        menuButton(.prevSession, "Previous Session")
        menuButton(.nextSession, "Next Session")
        menuButton(.swapSessionUp, "Move Session Up")
        menuButton(.swapSessionDown, "Move Session Down")

        Divider()

        ForEach(Array(configStore.config.popups.enumerated()), id: \.offset) { _, popup in
          if let chord = popup.shortcutChord {
            let (key, mods) = chord.swiftUI()
            Button("Toggle \(popup.name)") {
              NotificationCenter.default.post(
                name: .misttyPopupToggle,
                object: nil,
                userInfo: ["name": popup.name]
              )
            }
            .keyboardShortcut(key, modifiers: mods)
          }
        }
      }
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
  }

  @ViewBuilder
  private func kbShortcut<V: View>(
    _ action: ShortcutAction, on view: V
  ) -> some View {
    if let chord = configStore.config.shortcuts.primary(for: action) {
      let (key, mods) = chord.swiftUI()
      view.keyboardShortcut(key, modifiers: mods)
    } else {
      view
    }
  }

  /// Standard menu item: title + post the action's notification, with the
  /// user-configured shortcut attached. Replaces 20+ hand-written
  /// Button/post/kbShortcut triples that re-encoded the action→notification
  /// mapping ShortcutAction.notificationName already owns.
  @ViewBuilder
  private func menuButton(_ action: ShortcutAction, _ title: String) -> some View {
    kbShortcut(
      action,
      on: Button(title) {
        NotificationCenter.default.post(name: action.notificationName, object: nil)
      }
    )
  }

  /// Close Pane/Tab/Window share a guard: when a non-terminal window
  /// (e.g. Settings) is key, let the system close that window instead of
  /// routing the shortcut to the terminal.
  @ViewBuilder
  private func closeMenuButton(_ action: ShortcutAction, _ title: String) -> some View {
    kbShortcut(
      action,
      on: Button(title) {
        if windowsStore.isTerminalWindowKey() {
          DebugLog.shared.log("cmdw", "menu \(title) → posting notification")
          NotificationCenter.default.post(name: action.notificationName, object: nil)
        } else {
          DebugLog.shared.log(
            "cmdw",
            "menu \(title) → performClose on keyWindow=\(NSApp.keyWindow.map { "num=\($0.windowNumber) title=\"\($0.title)\"" } ?? "nil")"
          )
          NSApp.keyWindow?.performClose(nil)
        }
      }
    )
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
