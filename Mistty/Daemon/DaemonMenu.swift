import AppKit
import SwiftUI

@MainActor
final class DaemonMenu: NSObject, NSMenuItemValidation, NSMenuDelegate {
  private let coordinator: WindowCoordinator
  private let status = NSMenuItem()
  private let actions = NSMenu(title: "View")
  private var settings: NSWindow?
  private var windowMonitor: Any?

  init(coordinator: WindowCoordinator, delegate: AppDelegate) {
    self.coordinator = coordinator
    super.init()
    let main = NSMenu()
    func menu(_ title: String) -> NSMenu {
      let submenu = NSMenu(title: title)
      main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
      return submenu
    }
    let app = menu("Mistty")
    app.delegate = self
    app.addItem(status)
    app.addItem(withTitle: "About Mistty", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    app.addItem(.separator())
    app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
    app.addItem(.separator())
    let services = NSMenu(title: "Services")
    app.addItem(withTitle: services.title, action: nil, keyEquivalent: "").submenu = services
    NSApp.servicesMenu = services
    app.addItem(.separator())
    app.addItem(withTitle: "Hide Mistty", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
      .keyEquivalentModifierMask = [.option, .command]
    app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    app.addItem(.separator())
    app.addItem(withTitle: "Quit and End All Sessions…", action: #selector(AppDelegate.endAll), keyEquivalent: "")
      .target = delegate
    app.addItem(withTitle: "Quit Mistty", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let file = menu("File")
    file.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "n").target = self

    let edit = menu("Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    main.addItem(withTitle: actions.title, action: nil, keyEquivalent: "").submenu = actions
    reload()
    NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .misttyConfigDidReload, object: nil)

    let windows = menu("Window")
    windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
    NSApp.windowsMenu = windows
    NSApp.mainMenu = main
    windowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.handleShortcut(event, hasKeyWindow: NSApp.keyWindow != nil) == true ? nil : event
    }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    let message = coordinator.replica.statusMessage
    status.title = message ?? ""
    status.isHidden = message == nil
    status.isEnabled = false
  }

  func handleShortcut(_ event: NSEvent, hasKeyWindow: Bool) -> Bool {
    guard coordinator.replica.isReady, NSApp.modalWindow == nil else { return false }
    let shortcuts = coordinator.config.config.shortcuts
    if !hasKeyWindow && shortcuts.chords(for: .reopenClosedWindow).contains(where: { $0.matches(event) }) {
      NotificationCenter.default.post(name: .misttyReopenClosedWindow, object: nil)
      return true
    }
    guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
          event.charactersIgnoringModifiers?.lowercased() == "n",
          !hasKeyWindow || shortcuts.action(matching: Chord("cmd+n")!) == nil else { return false }
    coordinator.newWindow()
    return true
  }

  @objc private func reload() {
    actions.removeAllItems()
    for group in MisttyMenu.groups(MisttyConfig.current) where !group.isEmpty {
      if actions.numberOfItems > 0 { actions.addItem(.separator()) }
      for entry in group {
        let key = entry.chord.map { String($0.swiftUI().0.character) } ?? ""
        let item = actions.addItem(withTitle: entry.title, action: #selector(performItem(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = entry.chord?.modifiers ?? []
        item.representedObject = entry
        item.target = self
      }
    }
  }

  @objc private func performItem(_ sender: NSMenuItem) {
    (sender.representedObject as? MisttyMenu)?.perform(in: coordinator.store)
  }

  @objc private func newWindow() { coordinator.newWindow() }

  @objc private func openSettings() {
    if settings == nil {
      let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView {
        NotificationCenter.default.post(name: .misttyReloadConfig, object: nil)
      }))
      window.title = "Settings"
      window.isRestorable = false
      window.isReleasedWhenClosed = false
      window.center()
      settings = window
    }
    settings?.makeKeyAndOrderFront(nil)
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(openSettings) { return true }
    guard coordinator.replica.isReady else { return false }
    if let item = menuItem.representedObject as? MisttyMenu {
      switch item.notification {
      case .misttyReopenClosedWindow: return coordinator.replica.state.canReopenWindow
      case .misttyReloadConfig: return true
      case .misttyClosePane, .misttyCloseWindow, .misttyCloseTab: return NSApp.keyWindow != nil
      default: return coordinator.store.activeWindow != nil
      }
    }
    return true
  }
}
