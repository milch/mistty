import AppKit
import Foundation
#if DEBUG
  import GhosttyKit
  import IOSurface
#endif
import MisttyShared

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  /// Set by `MisttyApp.init()` right after the adaptor materializes us.
  var windowsStore: WindowsStore!

  /// Strong ref so the observer outlives init. Set by `MisttyApp.init()`.
  var observer: StateRestorationObserver?

  private var daemonMenu: DaemonMenu?
  private var coordinator: WindowCoordinator?

  static func runDaemon() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": true])
    MisttyApp.registerBundledFonts()
    _ = GhosttyAppManager.shared
    let coordinator = WindowCoordinator(replica: WorkspaceReplica(), config: ConfigStore())
    delegate.coordinator = coordinator
    delegate.windowsStore = coordinator.store
    withExtendedLifetime(delegate) { app.run() }
  }

  private var daemonMode: Bool { coordinator != nil }
  private var importData: Data?
  private let client = DaemonClient()
  private var welcome: Welcome?
  private var endingAll = false
  private var reconnect: Task<Void, Never>?

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard let coordinator else { return true }
    if !flag { coordinator.reopenApplication() }
    return false
  }

  func applicationWillTerminate(_ notification: Notification) {
    coordinator?.replica.onDisconnect = nil
    reconnect?.cancel()
    coordinator?.quit()
    client.disconnect()
    #if DEBUG || MISTTY_PROFILE
      if DaemonMode.fixtureRoot != nil {
        FileHandle.standardOutput.write(Data("terminated\n".utf8))
      }
    #endif
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard daemonMode else { return }
    Task { await connectDaemon() }
  }

  private func connectDaemon() async {
    guard let coordinator else { return }
    #if MISTTY_PROFILE
      let start = DispatchTime.now().uptimeNanoseconds
    #endif
    let data = importData
    importData = nil
    let launcher = DaemonLauncher(role: .gui) { data }
    do {
      if DaemonMode.enabled {
        do { welcome = try await launcher.connectOrStart(.GUI) }
        catch Startup.recovery {
          let alert = NSAlert()
          alert.messageText = "Restore the saved Mistty workspace?"
          alert.informativeText = "Restore the saved workspace with new jobs, or discard it and start fresh."
          alert.addButton(withTitle: "Restore Workspace")
          alert.addButton(withTitle: "Start Fresh")
          alert.addButton(withTitle: "Cancel")
          let response: NSApplication.ModalResponse
          #if DEBUG || MISTTY_PROFILE
            if DaemonMode.fixtureRoot != nil {
              switch ProcessInfo.processInfo.environment["MISTTY_FIXTURE_RECOVERY"] {
              case "restore": response = .alertFirstButtonReturn
              case "fresh": response = .alertSecondButtonReturn
              default: throw Startup.recovery
              }
            } else { response = alert.runModal() }
          #else
            response = alert.runModal()
          #endif
          guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else {
            NSApp.terminate(nil)
            return
          }
          welcome = try await launcher.connectOrStart(response == .alertFirstButtonReturn ? .restore : .fresh)
        }
      } else {
        guard let live = try await Task.detached(operation: { try launcher.connect() }).value else { throw Startup.unavailable }
        welcome = live
      }
      guard let welcome, let attachment = welcome.attachment,
            let socket = launcher.takeConnection() else { throw Startup.invalid }
      client.onStop = { NSApp.terminate(nil) }
      coordinator.configure(client, attachment: attachment)
      try await client.attach(welcome: welcome, connection: socket, replica: coordinator.replica)
      if DaemonMode.fixtureRoot == nil {
        NotificationService.shared.start(windowsStore: coordinator.store)
        ClipboardPermissionCoordinator.shared.start(windowsStore: coordinator.store)
      }
      #if DEBUG
        if DaemonMode.fixtureRoot != nil {
          coordinator.replica.onBanner = { [weak self] _ in self?.fixtureBanners += 1 }
          client.clipboard = DaemonClient.Clipboard(
            attachment: attachment, read: { nil }, write: { _ in },
            prompt: { [weak self] _, complete in
              self?.fixturePrompts += 1
              complete(.denyOnce)
              return nil
            }, reply: { [weak client] in client?.reply($0) })
        }
      #endif
      coordinator.replica.onDisconnect = { [weak self] in self?.resumeDaemon() }
      daemonMenu = DaemonMenu(coordinator: coordinator, delegate: self)
      #if MISTTY_PROFILE
        FileHandle.standardOutput.write(Data("attached \(getpid())\n".utf8))
        Thread.detachNewThread {
          _ = readLine()
          DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        try await DaemonProfile.run(coordinator, start: start)
      #elseif DEBUG
        if DaemonMode.fixtureRoot != nil {
          FileHandle.standardOutput.write(Data("attached \(getpid())\n".utf8))
          Thread.detachNewThread { [weak self] in
            while let action = readLine() {
              DispatchQueue.main.async { [weak self] in self?.driveFixture(action, coordinator: coordinator) }
              if action == "quit" { break }
            }
          }
        }
      #endif
    } catch {
      if case Handshake.Failure.busy = error,
         let identifier = Bundle.main.bundleIdentifier,
         NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
           guard $0.processIdentifier != getpid() else { return false }
           #if DEBUG || MISTTY_PROFILE
             if DaemonMode.fixtureRoot != nil {
               guard $0.bundleURL == Bundle.main.bundleURL else { return false }
               FileHandle.standardOutput.write(Data("busy \($0.processIdentifier)\n".utf8))
               return true
             }
           #endif
           return $0.activate(options: [.activateAllWindows])
         }) {
        NSApp.terminate(nil)
        return
      }
      #if DEBUG || MISTTY_PROFILE
        if DaemonMode.fixtureRoot != nil {
          FileHandle.standardOutput.write(Data("rejected \(error.localizedDescription)\n".utf8))
          NSApp.terminate(nil)
          return
        }
      #endif
      let alert = NSAlert(error: error)
      alert.runModal()
      NSApp.terminate(nil)
    }
  }

  private func resumeDaemon() {
    guard let coordinator, let epoch = welcome?.epoch, reconnect == nil else { return }
    reconnect = Task {
      defer { reconnect = nil }
      client.disconnect()
      coordinator.replica.connectionMessage = "Reconnecting to Mistty daemon…"
      for delay in [200, 500, 1000, 2000, 5000] {
        do {
          try await Task.sleep(for: .milliseconds(delay))
          let launcher = DaemonLauncher(role: .gui)
          let live = try await Task.detached {
            guard try launcher.status().epoch == epoch else { throw Handshake.Failure.changed }
            return try launcher.connect()
          }.value
          try Task.checkCancellation()
          guard let live, live.epoch == epoch, let attachment = live.attachment,
                let socket = launcher.takeConnection() else { throw Startup.unavailable }
          coordinator.configure(client, attachment: attachment)
          try await client.attach(welcome: live, connection: socket, replica: coordinator.replica)
          welcome = live
          _ = try? MisttyConfig.reload()
          return
        } catch is CancellationError {
          return
        } catch Handshake.Failure.changed {
          coordinator.replica.connectionMessage = "The daemon changed. Relaunch Mistty to attach."
          return
        } catch let mismatch as Handshake.Incompatibility {
          coordinator.replica.connectionMessage = mismatch.localizedDescription
          return
        } catch {
          continue
        }
      }
      coordinator.replica.connectionMessage = "Connection lost. Relaunch Mistty to check your sessions."
    }
  }

  #if DEBUG
    private var fixtureBanners = 0
    private var fixturePrompts = 0
    private var fixtureApproval = false
    private var fixtureConfirmation = ""
    private var copied = false
    private var popupInputBlocked = false

    private func typeFixtureKeys(_ keys: String, in terminal: TerminalSurfaceView, window: NSWindow) {
      let codes: [Character: UInt16] = [
        "i": 34, "m": 46, "s": 1, "t": 17, "y": 16, "p": 35, "r": 15, "o": 31, "f": 3,
        "\u{1b}": 53, ":": 41, "q": 12, "!": 18, "\r": 36
      ]
      for key in keys {
        let shift = key == ":" || key == "!"
        for eventType in [NSEvent.EventType.keyDown, .keyUp] {
          guard let code = codes[key],
             let event = NSEvent.keyEvent(with: eventType, location: .zero,
               modifierFlags: shift ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
               windowNumber: window.windowNumber, context: nil, characters: String(key),
               charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code)
          else { exit(EX_DATAERR) }
          if eventType == .keyDown { terminal.keyDown(with: event) }
          else { terminal.keyUp(with: event) }
        }
      }
    }

    private func driveFixture(_ action: String, coordinator: WindowCoordinator) {
      if action == "quit" { NSApp.terminate(nil); return }
      if action == "disconnect" {
        client.disconnect()
        if coordinator.store.windows.isEmpty, let menu = NSApp.mainMenu?.items.first?.submenu {
          daemonMenu?.menuNeedsUpdate(menu)
          guard menu.items.contains(where: {
            !$0.isHidden && $0.title == coordinator.replica.connectionMessage
          }) else { exit(EX_DATAERR) }
        }
        return
      }
      let store = coordinator.store
      let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
      let session = store.activeWindow?.activeSession
      let active = session?.activePopup?.pane ?? session?.activeTab?.activePane
      let surface = active?.surfaceViewIfLoaded
      let window = surface?.window
      if action == "cancel-end" || action == "confirm-end" {
        fixtureApproval = action == "confirm-end"
        guard let item = items.first(where: { $0.action == #selector(endAll) }), item.target === self,
              let selector = item.action else { exit(EX_DATAERR) }
        item.menu?.update()
        guard validateMenuItem(item), store.focusedWindow() == nil || item.isEnabled,
              NSApp.sendAction(selector, to: self, from: item) else { exit(EX_DATAERR) }
      } else if action == "search", let active, let surface {
        let controller = CopyModeController()
        var state = controller.makeInitialState(reader: surface)
        state.searchQuery = "fixture-live"
        controller.runSearch(&state, direction: .forward, reader: surface)
        active.copyModeState = state
      } else if action == "leave-search" {
        active?.copyModeState = nil
      } else if action == "pixel" {
        var pixel: [UInt8] = []
        if let image = surface?.layer?.contents as? IOSurface,
           image.width > 0, image.height > 0, image.bytesPerElement == 4,
           image.lock(options: .readOnly, seed: nil) == KERN_SUCCESS {
          defer { image.unlock(options: .readOnly, seed: nil) }
          let offset = image.bytesPerRow * (image.height / 2) + (image.width / 2) * 4
          let bytes = image.baseAddress.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
          pixel = [bytes[2], bytes[1], bytes[0]]
        }
        guard let data = try? JSONEncoder().encode(pixel) else { exit(EX_DATAERR) }
        FileHandle.standardOutput.write(data + [10])
      } else if action == "screen" {
        var info = stat()
        guard fstat(STDOUT_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { exit(EX_USAGE) }
        var state: [String: Any] = [:]
        if let surface, let native = surface.surface, surface.remote != nil, let window,
           window.isVisible, window.firstResponder === surface, let grid = surface.viewportGridSize() {
          window.displayIfNeeded()
          ghostty_surface_draw(native)
          if let viewport = surface.readText(startRow: 0, startCol: 0, endRow: grid.rows - 1,
                                             endCol: grid.cols - 1),
             let screen = surface.readText(startRow: 0, startCol: 0, endRow: Int(UInt32.max),
                                           endCol: grid.cols - 1, pointTag: GHOSTTY_POINT_SCREEN) {
            state = ["columns": grid.cols, "rows": grid.rows, "viewport": viewport, "screen": screen]
          }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { exit(EX_DATAERR) }
        FileHandle.standardOutput.write(data + [10])
      } else if let keys = ["edit": "imisty", "append": "proof", "exit": "\u{1b}:q!\r"][action],
                let window, let surface, window.firstResponder === surface {
        typeFixtureKeys(keys, in: surface, window: window)
      } else if action == "inspect" {
        if let menu = NSApp.mainMenu?.items.first?.submenu { daemonMenu?.menuNeedsUpdate(menu) }
        let views = coordinator.replica.state.panes.compactMap { coordinator.resolve($0.identity)?.surfaceViewIfLoaded }
        let mounted = views.filter { $0.remote != nil && $0.window?.isVisible == true && $0.bounds.width > 0 }
        let text = surface?.viewportGridSize().flatMap {
          surface?.readText(startRow: 0, startCol: 0, endRow: $0.rows - 1, endCol: $0.cols - 1)
        } ?? ""
        let markers = ["fixture-ready", "fixture-live", "fixture-hidden", "fixture-key", "fixture-paste",
                       "fixture-ime", "fixture-mouse", "fixture-top", "fixture-bottom"].filter { text.contains($0) }
        let result: [String: Any] = [
          "windows": store.trackedNSWindows.filter { $0.window?.isVisible == true }.map(\.id).sorted(),
          "mounted": mounted.compactMap { $0.pane?.id }.sorted(),
          "selected": active?.id ?? -1,
          "responder": window != nil && window?.firstResponder === surface,
          "rendered": surface?.layer?.contents != nil,
          "markers": markers,
          "copied": copied,
          "matches": active?.copyModeState?.searchMatchTotal ?? 0,
          "background": GhosttyAppManager.shared.fixtureBackground,
          "banners": fixtureBanners,
          "prompts": fixturePrompts,
          "confirmation": fixtureConfirmation,
          "reviewed": store.reviewedTerminal?.id ?? -1,
          "popupInputBlocked": popupInputBlocked,
          "columns": surface?.viewportGridSize()?.cols ?? 0,
          "font": MisttyConfig.current.fontSize ?? -1,
          "notifications": MisttyConfig.current.notifications.enabled,
          "menus": items.map(\.title),
          "build": Handshake.build,
          "owner": welcome?.build ?? "",
          "codec": welcome?.codec ?? "",
          "attachment": coordinator.replica.isReady ? welcome?.attachment?.uuidString ?? "" : "",
          "panes": coordinator.replica.state.panes.count,
          "key": store.focusedWindow()?.id ?? -1
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result) {
          FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
      } else if action == "popup", let session, let active, let surface, let window,
                window.firstResponder === surface, let grid = surface.viewportGridSize() {
        active.copyModeState = CopyModeState(rows: grid.rows, cols: grid.cols)
        coordinator.replica.enqueue(.openPopup(session: session.id, definition: .init(name: "cat", command: "/bin/cat"))) {
          [weak self] result in
          guard case .success = result, let popup = session.activePopup, popup.pane.remoteCursor == nil,
                window.firstResponder !== surface, !surface.acceptsKeyboardInput, active.isCopyModeActive,
                store.activeWindow?.copyModeInputPane == nil else { return }
          let range = NSRange(location: NSNotFound, length: 0)
          surface.setMarkedText("ignored", selectedRange: NSRange(), replacementRange: range)
          surface.insertText("fixture-stale-ime\n", replacementRange: range)
          TerminalSurfaceView.pasteboard.clearContents()
          TerminalSurfaceView.pasteboard.setString("fixture-stale-paste\n", forType: .string)
          surface.paste(nil)
          if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "x",
            charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) {
            surface.keyDown(with: event)
            self?.popupInputBlocked = !surface.hasMarkedText()
          }
        }
      } else if action == "key", let surface, let window, window.firstResponder === surface,
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                  timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f700}",
                  charactersIgnoringModifiers: "\u{f700}", isARepeat: false, keyCode: 126) {
        surface.keyDown(with: key)
        let point = surface.convert(NSPoint(x: 30, y: 60), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
            clickCount: 1, pressure: 1) else { return }
          if type == .leftMouseDown { surface.mouseDown(with: event) } else { surface.mouseUp(with: event) }
        }
      } else if action == "input", let surface, let window, window.firstResponder === surface {
        surface.setMarkedText("fixture-ime", selectedRange: NSRange(location: 0, length: 0),
                              replacementRange: NSRange(location: NSNotFound, length: 0))
        surface.insertText("fixture-ime\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        TerminalSurfaceView.pasteboard.clearContents()
        TerminalSurfaceView.pasteboard.setString("fixture-paste\n", forType: .string)
        surface.paste(nil)
      } else if action == "copy", let surface, let item = items.first(where: { $0.title == "Copy" }),
                let selector = item.action {
        item.menu?.update()
        let empty = !surface.validateMenuItem(item)
        surface.selectAll(nil)
        item.menu?.update()
        copied = empty && surface.validateMenuItem(item)
          && NSApp.sendAction(selector, to: surface, from: item)
          && TerminalSurfaceView.pasteboard.string(forType: .string)?.contains("fixture-live") == true
      } else if action == "scroll" {
        surface?.runBindingAction("scroll_to_top")
      } else if action == "bottom" {
        surface?.runBindingAction("scroll_to_bottom")
      } else if action == "resize" || action == "restore-size" {
        store.activeWindow?.fixtureInset = action == "resize" ? 150 : 0
      } else if action == "reload" {
        NotificationCenter.default.post(name: .misttyReloadConfig, object: nil)
      } else if action == "close" {
        store.activeWindow.flatMap { store.trackedNSWindow(byId: $0.id) }?.window?.performClose(nil)
      } else if action == "new" || action == "reopen" {
        let key = action == "new" ? "n" : "T"
        let modifiers: NSEvent.ModifierFlags = action == "new" ? .command : [.command, .shift]
        if let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
          isARepeat: false, keyCode: action == "new" ? 45 : 17) {
          if store.windows.isEmpty, NSApp.keyWindow != nil {
            _ = daemonMenu?.handleShortcut(event, hasKeyWindow: false)
          } else {
            NSApp.sendEvent(event)
          }
        }
      } else if ["Split Pane Horizontally", "Reopen Closed Window", "Toggle Sidebar"].contains(action),
                let item = items.first(where: { $0.title == action }), let selector = item.action,
                let target = item.target as? DaemonMenu, target.validateMenuItem(item) {
        _ = NSApp.sendAction(selector, to: target, from: item)
      }
    }
  #endif

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    guard menuItem.action == #selector(endAll) else { return true }
    return !endingAll && coordinator?.replica.isReady == true
  }

  @objc func endAll(_ sender: Any?) {
    guard !endingAll, let coordinator, let welcome, coordinator.replica.isReady else { return }
    endingAll = true
    Task {
      defer { endingAll = false }
      let launcher = DaemonLauncher(role: .gui)
      do {
        let status = try await Task.detached { try launcher.status() }.value
        guard coordinator.replica.isReady, self.welcome?.attachment == welcome.attachment else {
          throw Handshake.Failure.changed
        }
        let choice = try Self.confirmEndAll(status, epoch: welcome.epoch) { alert in
          #if DEBUG
            if DaemonMode.fixtureRoot != nil {
              fixtureConfirmation = alert.informativeText
              return fixtureApproval ? .alertSecondButtonReturn : .alertFirstButtonReturn
            }
          #endif
          return alert.runModal()
        }
        guard let approved = choice else { return }
        guard coordinator.replica.isReady, self.welcome?.attachment == welcome.attachment else {
          throw Handshake.Failure.changed
        }
        try await Task.detached { try launcher.stop(approved) }.value
        NSApp.terminate(nil)
      } catch {
        #if DEBUG
          if DaemonMode.fixtureRoot != nil { exit(EX_DATAERR) }
        #endif
        NSAlert(error: error).runModal()
      }
    }
  }

  static func confirmEndAll(
    _ status: DaemonStatus, epoch: UUID,
    present: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
  ) throws -> DaemonStatus? {
    guard status.epoch == epoch else { throw Handshake.Failure.changed }
    guard status.windows > 0 || status.panes > 0 else { return status }
    let alert = NSAlert()
    alert.messageText = "Quit and End All Sessions?"
    let panes = status.panes == 1 ? "1 pane" : "\(status.panes) panes"
    let windows = status.windows == 1 ? "1 window" : "\(status.windows) windows"
    alert.informativeText = "This will close \(panes) across \(windows), end their shells and foreground jobs, and clear the saved workspace."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Quit and End All Sessions").hasDestructiveAction = true
    return present(alert) == .alertSecondButtonReturn ? status : nil
  }

  private static let coderKey = "workspace"

  func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Multi-window terminal: closing all windows should keep the app running
    // (Cmd+N spawns a fresh empty window; Reopen Closed Window restores).
    return false
  }

  func application(_ app: NSApplication, willEncodeRestorableState coder: NSCoder) {
    guard !daemonMode else { return }
    guard let windowsStore else {
      DebugLog.shared.log("restore", "willEncode: no store wired")
      return
    }
    let snapshot = windowsStore.takeSnapshot()
    do {
      let data = try JSONEncoder().encode(snapshot)
      coder.encode(data as NSData, forKey: Self.coderKey)
      let totalSessions = snapshot.windows.flatMap(\.sessions).count
      DebugLog.shared.log(
        "restore",
        "encoded snapshot: \(totalSessions) sessions, \(data.count) bytes")
    } catch {
      DebugLog.shared.log("restore", "encode failed: \(error)")
    }
  }

  func application(_ app: NSApplication, didDecodeRestorableState coder: NSCoder) {
    if daemonMode {
      if let data = coder.decodeObject(of: NSData.self, forKey: Self.coderKey) as Data? {
        importData = data
      }
      return
    }
    guard let windowsStore else {
      DebugLog.shared.log("restore", "didDecode: no store wired")
      return
    }
    guard let data = coder.decodeObject(of: NSData.self, forKey: Self.coderKey) as Data?
    else {
      DebugLog.shared.log("restore", "no workspace data in coder")
      return
    }
    do {
      let snapshot = try JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
      if let bad = snapshot.unsupportedVersion {
        DebugLog.shared.log("restore", "unsupported version \(bad); starting empty")
        return
      }
      let config = MisttyConfig.current.restore
      windowsStore.restore(from: snapshot, config: config)
      let totalSessions = snapshot.windows.flatMap(\.sessions).count
      DebugLog.shared.log(
        "restore",
        "decoded snapshot: restored \(totalSessions) sessions")
    } catch {
      DebugLog.shared.log("restore", "decode failed: \(error)")
    }
  }
}
