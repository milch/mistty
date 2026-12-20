import AppKit
import Foundation
import MisttyShared

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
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
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard daemonMode else { return }
    Task { await connectDaemon() }
  }

  private func connectDaemon() async {
    guard let coordinator else { return }
    let data = importData
    importData = nil
    let launcher = DaemonLauncher(role: .gui) { data }
    do {
      if DaemonMode.enabled {
        do { welcome = try await launcher.connectOrStart(.GUI) }
        catch Startup.recovery {
          let alert = NSAlert()
          alert.messageText = "Mistty daemon jobs were lost"
          alert.informativeText = "Restore the saved workspace with new jobs, or discard it and start fresh."
          alert.addButton(withTitle: "Restore Workspace")
          alert.addButton(withTitle: "Start Fresh")
          alert.addButton(withTitle: "Cancel")
          let response = alert.runModal()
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
      guard let welcome, let socket = launcher.takeConnection() else { throw Startup.invalid }
      try await client.attach(welcome: welcome, connection: socket, replica: coordinator.replica)
      coordinator.replica.onDisconnect = { [weak self] in self?.resumeDaemon() }
      daemonMenu = DaemonMenu(coordinator: coordinator, delegate: self)
      #if DEBUG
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
           $0.processIdentifier != getpid() && $0.activate(options: [.activateAllWindows])
         }) {
        NSApp.terminate(nil)
        return
      }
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
      for delay in [200, 500, 1000, 2000, 5000] {
        do {
          try await Task.sleep(for: .milliseconds(delay))
          let launcher = DaemonLauncher(role: .gui)
          let live = try await Task.detached {
            guard try launcher.status().epoch == epoch else { throw Handshake.Failure.changed }
            return try launcher.connect()
          }.value
          try Task.checkCancellation()
          guard let live, live.epoch == epoch, let socket = launcher.takeConnection() else { return }
          try await client.attach(welcome: live, connection: socket, replica: coordinator.replica)
          welcome = live
          return
        } catch is CancellationError {
          return
        } catch Handshake.Failure.changed {
          return
        } catch Handshake.Failure.incompatible {
          return
        } catch {
          continue
        }
      }
    }
  }

  #if DEBUG
    private func driveFixture(_ action: String, coordinator: WindowCoordinator) {
      if action == "quit" { NSApp.terminate(nil); return }
      if action == "disconnect" { client.disconnect(); return }
      let store = coordinator.store
      let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
      if action == "inspect" {
        let result: [String: Any] = [
          "windows": store.trackedNSWindows.filter { $0.window?.isVisible == true }.map(\.id).sorted(),
          "menus": items.map(\.title),
          "attachment": coordinator.replica.isReady ? welcome?.attachment?.uuidString ?? "" : "",
          "panes": coordinator.replica.state.panes.count,
          "key": store.focusedWindow()?.id ?? -1
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result) {
          FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
      } else if action == "close" {
        store.activeWindow.flatMap { store.trackedNSWindow(byId: $0.id) }?.window?.performClose(nil)
      } else if action == "new" || action == "reopen" {
        let key = action == "new" ? "n" : "T"
        let modifiers: NSEvent.ModifierFlags = action == "new" ? .command : [.command, .shift]
        if let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
          isARepeat: false, keyCode: action == "new" ? 45 : 17) {
          NSApp.sendEvent(event)
        }
      } else if ["Split Pane Horizontally", "Reopen Closed Window"].contains(action),
                let item = items.first(where: { $0.title == action }), let selector = item.action,
                let target = item.target as? DaemonMenu, target.validateMenuItem(item) {
        _ = NSApp.sendAction(selector, to: target, from: item)
      }
    }
  #endif

  @objc func endAll() {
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
        guard let approved = try Self.confirmEndAll(status, epoch: welcome.epoch) else { return }
        guard coordinator.replica.isReady, self.welcome?.attachment == welcome.attachment else {
          throw Handshake.Failure.changed
        }
        try await Task.detached { try launcher.stop(approved) }.value
        NSApp.terminate(nil)
      } catch {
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
    alert.informativeText = "This will terminate all jobs in \(panes) across \(windows) and clear the saved workspace."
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
