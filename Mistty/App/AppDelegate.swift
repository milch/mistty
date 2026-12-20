import AppKit
import Foundation
import MisttyShared

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  /// Set by `MisttyApp.init()` right after the adaptor materializes us.
  var windowsStore: WindowsStore!

  /// Strong ref so the observer outlives init. Set by `MisttyApp.init()`.
  var observer: StateRestorationObserver?

  private var daemonMode = false
  private var importData: Data?
  private(set) var daemonConnection: FileHandle?
  private(set) var welcome: Welcome?

  static func runDaemon() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    delegate.daemonMode = true
    app.delegate = delegate
    UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": true])
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard daemonMode else { return }
    Task { await connectDaemon() }
  }

  private func connectDaemon() async {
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
        guard let live = try launcher.connect() else { throw Startup.unavailable }
        welcome = live
      }
      daemonConnection = launcher.takeConnection()
      #if DEBUG
        if DaemonMode.fixtureRoot != nil {
          FileHandle.standardOutput.write(Data("attached \(getpid())\n".utf8))
          Thread.detachNewThread {
            if readLine() == "quit" { DispatchQueue.main.async { NSApp.terminate(nil) } }
          }
        }
      #endif
    } catch {
      let alert = NSAlert(error: error)
      alert.runModal()
      NSApp.terminate(nil)
    }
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
