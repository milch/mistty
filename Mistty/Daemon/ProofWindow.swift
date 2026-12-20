#if DEBUG
import AppKit
import GhosttyKit
import MisttyShared

@MainActor
final class ProofWindow: NSObject, NSApplicationDelegate {
    private let paths: DaemonPaths
    private let display = ProofDisplay()
    private lazy var remote = RemoteSurface(sink: display)
    private let client = DaemonClient()
    private var session: Task<Void, Never>?

    var window: NSWindow { display.window }
    var terminal: TerminalSurfaceView? { display.terminal }

    private static var driven: Bool {
        ProcessInfo.processInfo.environment["MISTTY_PROOF_DRIVER"] == "1"
            && Bundle.main.bundleIdentifier?.hasPrefix("com.mistty.proof.") == true
    }

    static func run() {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == "--daemon-proof" else { exit(EX_USAGE) }
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        guard args[2] == "/private/tmp/" + root.lastPathComponent,
              root.lastPathComponent.hasPrefix("mistty-") else { exit(EX_USAGE) }
        let app = NSApplication.shared
        app.setActivationPolicy(driven ? .accessory : .regular)
        let delegate = ProofWindow(paths: DaemonPaths(fixtureRoot: root.path))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private init(paths: DaemonPaths) {
        self.paths = paths
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let application = NSMenu()
        application.addItem(withTitle: "Quit Mistty Proof", action: #selector(NSApplication.terminate(_:)),
                            keyEquivalent: "q")
        let item = NSMenuItem()
        item.submenu = application
        menu.addItem(item)
        NSApp.mainMenu = menu
        window.center()
        if Self.driven {
            window.orderFrontRegardless()
            Thread.detachNewThread {
                while let command = readLine() {
                    DispatchQueue.main.sync { (NSApp.delegate as? ProofWindow)?.drive(command) }
                }
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        session = Task { await connect() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        session?.cancel()
        client.disconnect()
        remote.disconnect()
        display.shutdown()
    }

    private func connect() async {
        var reconnect = ProofReconnect()
        while !Task.isCancelled {
            let start = ContinuousClock.now
            do {
                let welcome = try await client.attach(paths: paths)
                reconnect.didAttach()
                guard let cursor = client.cursor, let id = welcome.attachment else {
                    throw RemoteSurface.Failure.invalidStream
                }
                let stream = try await client.subscribe(cursor.pane)
                try Task.checkCancellation()
                try remote.begin(cursor, attachment: id, send: client.send)
                for try await frame in stream {
                    try Task.checkCancellation()
                    try remote.accept(frame)
                    if case .snapshotEnd = frame.kind {
                        try await client.flushReady()
                        try Task.checkCancellation()
                        try remote.confirmReady(cursor)
                    }
                }
                throw RemoteSurface.Failure.disconnected
            } catch {
                client.disconnect()
                remote.disconnect()
                guard !Task.isCancelled else { return }
                let next = reconnect.after(error, elapsed: start.duration(to: .now))
                display.show(next.message)
                guard let delay = next.delay else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func drive(_ command: String) {
        if command == "quit" { NSApp.terminate(nil); return }
        guard let terminal, let surface = terminal.surface, let grid = terminal.viewportGridSize(),
              terminal.window === window, window.isVisible else {
            FileHandle.standardOutput.write(Data("{}\n".utf8))
            return
        }
        switch command {
        case "inspect": break
        case "resize": window.setContentSize(NSSize(width: 690, height: 405))
        case "scroll": terminal.runBindingAction("scroll_to_top")
        case "edit": type("imisty", in: terminal)
        case "append": type("proof", in: terminal)
        case "exit": type("\u{1b}:q!\r", in: terminal)
        default: exit(EX_USAGE)
        }
        window.displayIfNeeded()
        ghostty_surface_draw(surface)
        guard let viewport = terminal.readText(startRow: 0, startCol: 0, endRow: grid.rows - 1,
                                                endCol: grid.cols - 1),
              let screen = terminal.readText(startRow: 0, startCol: 0, endRow: Int(UInt32.max),
                                              endCol: grid.cols - 1, pointTag: GHOSTTY_POINT_SCREEN) else {
            exit(EX_DATAERR)
        }
        let state: [String: Any] = ["columns": grid.cols, "rows": grid.rows,
                                    "viewport": viewport, "screen": screen]
        guard let json = try? JSONSerialization.data(withJSONObject: state) else { exit(EX_DATAERR) }
        FileHandle.standardOutput.write(json + [10])
    }

    private func type(_ keys: String, in terminal: TerminalSurfaceView) {
        let codes: [Character: UInt16] = ["i": 34, "m": 46, "s": 1, "t": 17, "y": 16,
                                          "p": 35, "r": 15, "o": 31, "f": 3,
                                          "\u{1b}": 53, ":": 41, "q": 12, "!": 18, "\r": 36]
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

    fileprivate func tick() {
        if let app = display.app { ghostty_app_tick(app) }
    }
}

struct ProofReconnect {
    private var previouslyAttached = false
    private var delay = Duration.milliseconds(100)

    mutating func didAttach() { previouslyAttached = true }

    mutating func after(_ error: Error, elapsed: Duration) -> (message: String, delay: Duration?) {
        let message: String
        switch error {
        case Handshake.Failure.busy where !previouslyAttached:
            return ("Another GUI is attached", nil)
        case let mismatch as Handshake.Incompatibility:
            return (mismatch.localizedDescription, nil)
        case Handshake.Failure.incompatible:
            return ("Incompatible daemon", nil)
        case let failure as POSIXError where failure.code == .EPERM:
            return ("Cannot verify the private daemon socket", nil)
        case RemoteSurface.Failure.jobChanged:
            return ("The original job is no longer available", nil)
        case RemoteSurface.Failure.resync(.snapshotTooLarge):
            return ("Snapshot exceeds the transfer limit", nil)
        case RemoteSurface.Failure.resync(.continuationUnavailable):
            message = "Waiting for a complete terminal sequence…"
        case RemoteSurface.Failure.invalidStream:
            message = "Invalid terminal stream. Reconnecting…"
        default:
            message = "Disconnected. Reconnecting…"
        }
        if elapsed > .seconds(10) { delay = .milliseconds(100) }
        defer { delay = min(.seconds(5), delay * 2) }
        return (message, delay)
    }
}

@MainActor
private final class ProofDisplay: RemoteSurfaceSink {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    private(set) var terminal: TerminalSurfaceView?
    private var pending: TerminalSurfaceView?
    private(set) var app: ghostty_app_t?
    private let config: ghostty_config_t

    init() {
        guard ghostty_init(0, nil) == GHOSTTY_SUCCESS,
              let config = ghostty_config_new() else { exit(EX_SOFTWARE) }
        self.config = config
        ghostty_config_finalize(config)
        var callbacks = proofRuntime()
        guard let app = ghostty_app_new(&callbacks, config) else { exit(EX_SOFTWARE) }
        self.app = app
        window.title = "Mistty Proof"
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 200, height: 100)
        show("Connecting…")
    }

    func shutdown() {
        guard let app else { return }
        self.app = nil
        ghostty_app_free(app)
        ghostty_config_free(config)
    }

    func show(_ message: String) {
        let label = NSTextField(labelWithString: message)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        window.contentView = container
    }

    func restore(_ snapshot: SnapshotCut, write: @escaping @MainActor (Data) -> Void,
                 geometry: @escaping @MainActor (GridSize) -> Void) -> Bool {
        guard let app, let bounds = window.contentView?.bounds else { return false }
        pending = TerminalSurfaceView(remoteApp: app, frame: bounds, scale: window.backingScaleFactor,
                                      snapshot: snapshot, write: write, geometry: geometry)
        return pending != nil
    }

    func mount() {
        guard let pending else { return }
        self.pending = nil
        terminal = pending
        window.contentView = pending
        window.makeFirstResponder(pending)
    }

    func discard() {
        pending?.tearDownSurface()
        pending = nil
        if terminal != nil { window.contentView = nil }
        terminal?.tearDownSurface()
        terminal = nil
    }

    func apply(_ frame: PaneFrame) -> Bool {
        guard let native = terminal?.remote else { return false }
        switch frame.kind {
        case .output: return native.feed(frame.bytes)
        case .geometry(let size):
            return native.resize(columns: size.columns, rows: size.rows,
                                 pixelWidth: size.pixelWidth, pixelHeight: size.pixelHeight)
        default: return false
        }
    }
}

private func proofRuntime() -> ghostty_runtime_config_s {
    ghostty_runtime_config_s(
        userdata: nil, supports_selection_clipboard: false,
        wakeup_cb: { _ in
            DispatchQueue.main.async { (NSApp.delegate as? ProofWindow)?.tick() }
        },
        action_cb: { _, _, _ in true },
        read_clipboard_cb: { _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNSUPPORTED },
        confirm_read_clipboard_cb: { _, _, _, _ in },
        write_clipboard_cb: { _, _, _, _, _ in },
        close_surface_cb: { _, _ in }
    )
}
#endif
