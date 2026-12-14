import AppKit
import Foundation
import MisttyShared
import UserNotifications

/// Resolve the title shown in a macOS notification. OSC 9 carries no title,
/// so fall back through the emitting pane's process title, then the session
/// label, then a constant. Whitespace-only values are treated as empty.
func resolveNotificationTitle(
  rawTitle: String, processTitle: String?, sessionLabel: String
) -> String {
  let raw = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
  if !raw.isEmpty { return raw }
  if let processTitle = processTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
    !processTitle.isEmpty
  {
    return processTitle
  }
  let label = sessionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
  if !label.isEmpty { return label }
  return "Mistty"
}

func isUserViewingTab(
  appActive: Bool, windowActive: Bool, sessionActive: Bool, tabActive: Bool
) -> Bool {
  appActive && windowActive && sessionActive && tabActive
}

/// Cap program-controlled notification text. OSC 9 title/body come straight
/// from whatever runs in the pane; unbounded strings cost memory in the
/// notification store and make spoofing/spam cheap. 256 chars is far beyond
/// what a macOS banner can display.
func clampNotificationText(_ text: String, limit: Int = 256) -> String {
  text.count <= limit ? text : String(text.prefix(limit))
}

/// Owns the macOS desktop-notification integration. A single instance
/// (`shared`) consumes the in-process `.ghosttyDesktopNotification` event
/// exactly once — handling it per-window would post one banner per window.
@MainActor
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NotificationService()

  private weak var windowsStore: WindowsStore?
  private var didRequestAuthorization = false

  private override init() { super.init() }

  /// Wire up the service. Called once from `MisttyApp.init()` after the
  /// `WindowsStore` exists.
  func start(windowsStore: WindowsStore) {
    self.windowsStore = windowsStore
    UNUserNotificationCenter.current().delegate = self

    NotificationCenter.default.addObserver(
      forName: .ghosttyDesktopNotification, object: nil, queue: .main
    ) { [weak self] note in
      let rawTitle = note.userInfo?["title"] as? String ?? ""
      let body = note.userInfo?["body"] as? String ?? ""
      let paneID = note.userInfo?["paneID"] as? Int
      MainActor.assumeIsolated { self?.handleDesktopNotification(rawTitle: rawTitle, body: body, paneID: paneID) }
    }
    NotificationCenter.default.addObserver(
      forName: .misttyConfigDidReload, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.requestAuthorizationIfExplicitlyEnabled() }
    }

    // Defer the initial eager request one runloop tick so it doesn't run
    // mid-`MisttyApp.init()`.
    DispatchQueue.main.async { [weak self] in
      self?.requestAuthorizationIfExplicitlyEnabled()
    }
  }

  /// Request authorization up front, but only when the user explicitly wrote
  /// `[notifications] enabled = true`. Fresh installs that never touched the
  /// config are not prompted until the first notification actually fires.
  private func requestAuthorizationIfExplicitlyEnabled() {
    guard MisttyConfig.current.notifications.explicitlyEnabled else { return }
    requestAuthorizationIfNeeded()
  }

  /// Request macOS notification authorization at most once per process.
  private func requestAuthorizationIfNeeded() {
    guard !didRequestAuthorization else { return }
    didRequestAuthorization = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
  }

  private func handleDesktopNotification(rawTitle: String, body: String, paneID: Int?) {
    guard MisttyConfig.current.notifications.enabled else { return }

    // Default title for the unresolvable-pane path (pane closed between
    // emission and dispatch, or no surface userdata). Trim so a whitespace-
    // only title falls back, mirroring `resolveNotificationTitle`.
    let trimmedRaw = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    var title = trimmedRaw.isEmpty ? "Mistty" : trimmedRaw
    var threadID: String?
    var paneIdentity: PaneIdentity?

    if let paneID, let store = windowsStore, let resolved = store.pane(byId: paneID) {
      title = resolveNotificationTitle(
        rawTitle: rawTitle,
        processTitle: resolved.pane.processTitle,
        sessionLabel: resolved.session.sidebarLabel)
      threadID = String(resolved.session.id)
      paneIdentity = resolved.pane.identity
      let viewed = store.viewedPaneID == paneID
      store.record(.osc(title, body), paneID: paneID, viewed: viewed)
      if viewed { return }
    }

    requestAuthorizationIfNeeded()
    postBanner(title: title, body: body, paneIdentity: paneIdentity, threadID: threadID)
  }

  private func postBanner(title: String, body: String, paneIdentity: PaneIdentity?, threadID: String?) {
    let content = UNMutableNotificationContent()
    content.title = clampNotificationText(title)
    content.body = clampNotificationText(body)
    if let threadID { content.threadIdentifier = threadID }
    if let paneIdentity {
      content.userInfo = ["paneID": paneIdentity.id, "paneInstance": paneIdentity.instance.uuidString]
    }
    let request = UNNotificationRequest(
      identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { _ in }
  }

  static func bannerTarget(
    paneID: Int, paneInstance: String?, in store: WindowsStore
  ) -> Int? {
    guard let paneInstance, let instance = UUID(uuidString: paneInstance),
      store.pane(byId: paneID)?.pane.identity.instance == instance
    else { return nil }
    return paneID
  }

  // MARK: - UNUserNotificationCenterDelegate

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list])
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let paneID = response.notification.request.content.userInfo["paneID"] as? Int
    {
      let paneInstance = response.notification.request.content.userInfo["paneInstance"] as? String
      Task { @MainActor in
        guard let store = self.windowsStore,
          let target = Self.bannerTarget(paneID: paneID, paneInstance: paneInstance, in: store)
        else { return }
        store.focusAttention(paneID: target)
      }
    }
    completionHandler()
  }
}
