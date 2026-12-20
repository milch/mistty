import AppKit
import GhosttyKit

@main
@MainActor
struct SurfaceProbe {
    private static func firstRow(_ surface: ghostty_surface_t) -> String {
        var range = ghostty_selection_s()
        range.top_left.tag = GHOSTTY_POINT_ACTIVE
        range.top_left.coord = GHOSTTY_POINT_COORD_TOP_LEFT
        range.bottom_right.tag = GHOSTTY_POINT_ACTIVE
        range.bottom_right.coord = GHOSTTY_POINT_COORD_EXACT
        range.bottom_right.x = 16
        var text = ghostty_text_s()
        precondition(ghostty_surface_read_text(surface, range, &text))
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text!)
    }

    static func main() {
        let snapshot = FileHandle.standardInput.readDataToEndOfFile()
        precondition(!snapshot.isEmpty)
        _ = NSApplication.shared
        precondition(ghostty_init(0, nil) == GHOSTTY_SUCCESS)
        let config = ghostty_config_new()!
        defer { ghostty_config_free(config) }
        ghostty_config_finalize(config)
        var runtime = runtimeConfig()
        let app = ghostty_app_new(&runtime, config)!
        defer { ghostty_app_free(app) }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        defer { withExtendedLifetime(view) {} }
        var options = ghostty_surface_config_new()
        options.platform_tag = GHOSTTY_PLATFORM_MACOS
        options.platform = ghostty_platform_u(macos: .init(nsview: Unmanaged.passUnretained(view).toOpaque()))
        options.scale_factor = 1
        var writes = [Data]()
        var requests = [ghostty_surface_size_s]()
        func makeSurface(_ bytes: Data) -> NativeRemoteSurface? {
            "/usr/bin/touch '\(CommandLine.arguments[1])'".withCString { command in
                "forbidden".withCString { initial in
                    var options = options
                    options.command = command
                    options.initial_input = initial
                    return NativeRemoteSurface(app: app, config: options, snapshot: bytes,
                                         write: { writes.append($0) }, geometry: { requests.append($0) })
                }
            }
        }
        precondition(makeSurface(Data()) == nil)
        precondition(makeSurface(snapshot.dropLast()) == nil)
        precondition(makeSurface(snapshot + [0]) == nil)
        let fixture = CommandLine.arguments[2]
        let suffix = fixture == "utf8" ? Data([0xac, 0x21]) : Data("REVG\u{7}!".utf8)
        let expected = fixture == "utf8" ? "restored€!" : "restored!"
        for _ in 0..<3 {
            let remote = makeSurface(snapshot)!
            precondition(ghostty_surface_foreground_pid(remote.surface) == 0)
            precondition(firstRow(remote.surface).hasPrefix("restored"))
        }
        do {
            var received = Data()
            let remote = NativeRemoteSurface(app: app, config: options, snapshot: snapshot,
                                       write: { received.append($0) }, geometry: { _ in })!
            precondition(remote.feed(suffix))
            precondition(remote.feed(Data("\u{1b}[?2004h\u{1b}[?1000h\u{1b}[?1006h".utf8)))
            let text = String(repeating: "λ", count: 128)
            text.withCString { ghostty_surface_text(remote.surface, $0, UInt(text.utf8.count)) }
            precondition(received == Data("\u{1b}[200~\(text)\u{1b}[201~".utf8))
            received.removeAll()
            ghostty_surface_mouse_pos(remote.surface, 25, 25, GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(remote.surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(remote.surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            precondition(received.starts(with: "\u{1b}[<0;".utf8) && received.last == Character("m").asciiValue)
        }
        weak var released: NativeRemoteSurface?
        do {
            let remote = makeSurface(snapshot)!
            released = remote
            let surface = remote.surface
            let width: UInt32 = fixture == "utf8" ? 1000 : 800
            ghostty_surface_set_size(surface, width, 600)
            ghostty_surface_set_size(surface, width, 600)
            precondition(requests.first?.columns ?? 0 > 0)
            usleep(100_000)
            let before = ghostty_surface_size(surface)
            precondition(before.columns == 80 && before.rows == 24)
            precondition(!remote.resize(columns: 0, rows: 30, pixelWidth: 0, pixelHeight: 600))
            precondition(!remote.resize(columns: .max, rows: .max, pixelWidth: 1, pixelHeight: 1))
            precondition(!ghostty_surface_remote_resize(surface, ghostty_surface_size_s()))
            precondition(remote.resize(columns: 90, rows: 30, pixelWidth: 900, pixelHeight: 600))
            let after = ghostty_surface_size(surface)
            precondition(after.columns == 90 && after.rows == 30)
            if fixture != "utf8" {
                let payload = Data(repeating: 65, count: fixture == "osc52" ? 4096 : 16)
                precondition(remote.feed(payload))
                precondition(firstRow(surface).trimmingCharacters(in: .whitespaces) == "restored")
            }
            precondition(remote.feed(suffix))
            precondition(firstRow(surface).hasPrefix(expected))
            ghostty_surface_set_focus(surface, false)
            ghostty_surface_set_focus(surface, true)
            precondition(remote.feed(Data("\u{1b}[6n\u{7}\u{1b}]2;ignored\u{7}\u{1b}]52;c;?\u{7}".utf8)))
            let writes = "\u{1b}]52;c;QUJD\u{7}\u{1b}]5522;type=write\u{7}"
                + "\u{1b}]5522;type=wdata:mime=dGV4dC9wbGFpbg==;QUJD\u{7}\u{1b}]5522;type=wdata\u{7}"
            precondition(remote.feed(Data(writes.utf8)))
            ghostty_app_tick(app)
            var copies: [String] = []
            precondition(!remote.copySelection { copies.append($0) })
            let action = "select_all"
            precondition(ghostty_surface_binding_action(surface, action, UInt(action.utf8.count)))
            precondition(remote.copySelection { copies.append($0) })
            precondition(copies == [expected])
            var key = ghostty_input_key_s()
            key.action = GHOSTTY_ACTION_PRESS
            key.keycode = 0
            key.unshifted_codepoint = 97
            precondition("a".withCString {
                key.text = $0
                return ghostty_surface_key(surface, key)
            })
            usleep(100_000)
            ghostty_app_tick(app)
            ghostty_surface_draw(surface)
        }
        precondition(released == nil)
        ghostty_app_tick(app)
        let keys = writes.filter { $0 == Data([97]) }.count
        print(keys, writes.count - keys, requests.count)
    }
}

private func runtimeConfig() -> ghostty_runtime_config_s {
    ghostty_runtime_config_s(
        userdata: nil, supports_selection_clipboard: false, wakeup_cb: { _ in },
        action_cb: { _, _, action in
            switch action.tag {
            case GHOSTTY_ACTION_SET_TITLE, GHOSTTY_ACTION_RING_BELL,
                 GHOSTTY_ACTION_DESKTOP_NOTIFICATION, GHOSTTY_ACTION_PROGRESS_REPORT:
                preconditionFailure("duplicate terminal event")
            default: return true
            }
        },
        read_clipboard_cb: { _, _, _, _, _, _ in preconditionFailure("clipboard read") },
        confirm_read_clipboard_cb: { _, _, _, _ in preconditionFailure("clipboard prompt") },
        write_clipboard_cb: { _, _, _, _, _ in preconditionFailure("clipboard write") },
        close_surface_cb: { _, _ in preconditionFailure("unexpected close") }
    )
}
