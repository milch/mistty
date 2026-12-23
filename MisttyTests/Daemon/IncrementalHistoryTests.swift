import AppKit
import GhosttyKit
@testable import Mistty
import MisttyShared
import XCTest

@MainActor
final class IncrementalHistoryTests: XCTestCase {
    private func withApp(test: String = #function, clipboard: Bool = false, _ body: (ghostty_app_t) throws -> Void) throws {
        let name = String(test.prefix { $0 != "(" })
        if ProcessInfo.processInfo.environment["MISTTY_HISTORY_TEST"] != name {
            let root = URL(filePath: "/private/tmp/mistty-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest", "MisttyTests.IncrementalHistoryTests/\(name)",
                               Bundle(for: Self.self).bundlePath]
            child.environment = [
                "MISTTY_HISTORY_TEST": name, "MISTTY_FIXTURE_ROOT": root.path,
                "HOME": root.path, "CFFIXED_USER_HOME": root.path,
                "XDG_STATE_HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin"
            ]
            child.currentDirectoryURL = root
            let output = Pipe()
            child.standardOutput = output
            child.standardError = output
            try child.run()
            let watchdog = DispatchWorkItem {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
            defer { watchdog.cancel() }
            let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            child.waitUntilExit()
            let errors = log.split(separator: "\n").filter { $0.contains(".swift:") }
                .map { $0.prefix(while: { $0 != " " }) }
            XCTAssertTrue(child.terminationStatus == 0 && log.contains("Executed 1 test, with 0 failures"),
                          errors.joined(separator: "\n"))
            return
        }
        _ = NSApplication.shared
        XCTAssertEqual(ghostty_init(0, nil), GHOSTTY_SUCCESS)
        let config = try XCTUnwrap(ghostty_config_new())
        defer { ghostty_config_free(config) }
        ghostty_config_finalize(config)
        var runtime = Self.runtimeConfig()
        if clipboard { runtime.write_clipboard_cb = writeClipboardCallback }
        let app = try XCTUnwrap(ghostty_app_new(&runtime, config))
        defer { ghostty_app_free(app) }
        try body(app)
    }

    nonisolated private static func runtimeConfig() -> ghostty_runtime_config_s {
        ghostty_runtime_config_s(
            userdata: nil, supports_selection_clipboard: false, wakeup_cb: { _ in },
            action_cb: { _, _, _ in true },
            read_clipboard_cb: { _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNAVAILABLE },
            confirm_read_clipboard_cb: { _, _, _, _ in },
            write_clipboard_cb: { _, _, _, _, _ in }, close_surface_cb: { _, _ in }
        )
    }

    private func image(_ pixels: String) -> String {
        "\u{1B}_Ga=t,f=24,s=1,v=1,i=7,q=2;\(pixels)\u{1B}\\"
    }

    private func snapshot() throws -> Data {
        let text = (1...10_024).map { "row-\($0)" }.joined(separator: "\r\n")
        let input = Data((text + image("/wAA")).utf8) + [0xE2, 0x82]
        return try DaemonFixture.probeBytes(JSONSerialization.data(withJSONObject: [
            "snapshot": true, "chunks": [input.base64EncodedString()]
        ]))
    }

    private func view(_ app: ghostty_app_t, _ bytes: Data, progressive: Bool,
                      write: @escaping @MainActor (Data) -> Void = { _ in XCTFail() },
                      geometry: @escaping @MainActor (GridSize) -> Void = { _ in }) throws -> TerminalSurfaceView {
        let cut = SnapshotCut(
            cursor: PaneCursor(epoch: UUID(), pane: PaneIdentity(id: 1), generation: UUID(), sequence: 1),
            size: GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480),
            configRevision: 1, bytes: bytes)
        return try XCTUnwrap(TerminalSurfaceView(remoteApp: app, frame: NSRect(x: 0, y: 0, width: 800, height: 480),
            scale: 1, snapshot: cut, progressive: progressive, write: write, geometry: geometry))
    }

    func testCopyModeScrollOnDaemonSurface() async throws {
        try withApp { app in
            let input = Data("\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?1006h".utf8)
            let bytes = try DaemonFixture.probeBytes(JSONSerialization.data(withJSONObject: [
                "snapshot": true, "chunks": [input.base64EncodedString()]
            ]))
            var output = Data()
            let surface = try view(app, bytes, progressive: false, write: { output.append($0) })
            defer { surface.tearDownSurface() }
            let model = WorkspaceModel()
            try model.generated(.createWindow())
            try model.generated(.createSession(window: 1, name: "test", directory: URL(filePath: "/private/tmp")))
            var metadata = try XCTUnwrap(model.state.activePane)
            let pane = MisttyPane(remote: metadata.identity)
            let controller = CopyModeController()
            let config = CopyModeController.Config(scrolloff: 0, hintAlphabet: "asdf", hintUppercaseAction: .open)
            surface.pane = pane
            pane.project(metadata)
            XCTAssertFalse(surface.canReportAgentScroll)
            for agent in ["claude", "codex"] {
                metadata.attention.apply(.agent(agent, .idle), viewed: true, sequence: 1)
                metadata.foregroundScrollAgent = nil
                pane.project(metadata)
                XCTAssertTrue(surface.canReportAgentScroll)
                output.removeAll()
                var state = controller.makeInitialState(reader: surface)
                let result = controller.handleKey(key: "u", keyStr: "u", keyCode: 0, modifiers: .control,
                                                  state: &state, config: config, reader: surface)
                XCTAssertEqual(result, .awaitRedraw)
                XCTAssertTrue(output.starts(with: "\u{1B}[<64;".utf8))
            }
            metadata.foregroundScrollAgent = false
            pane.project(metadata)
            XCTAssertFalse(surface.canReportAgentScroll)
            metadata.foregroundScrollAgent = true
            metadata.attention.apply(.exit, viewed: true, sequence: 2)
            pane.project(metadata)
            XCTAssertTrue(surface.canReportAgentScroll)
            let remote = try XCTUnwrap(surface.remote)
            @MainActor func render(_ first: Int) {
                let lines = (first..<(first + 22)).map { "reply \($0)" } + ["", "draft"]
                let frame = "\u{1B}[H\u{1B}[2J" + lines.joined(separator: "\r\n")
                XCTAssertTrue(remote.feed(Data(frame.utf8)))
            }
            render(2)
            var state = CopyModeState(rows: 24, cols: 80, cursorRow: 21)
            @MainActor func press(_ key: Character) -> CopyModeController.KeyResult {
                controller.handleKey(key: key, keyStr: String(key), keyCode: 0, modifiers: [],
                                     state: &state, config: config, reader: surface)
            }
            XCTAssertEqual(press("V"), .consume)
            XCTAssertEqual(press("H"), .consume)
            output.removeAll()
            XCTAssertEqual(press("k"), .awaitRedraw)
            XCTAssertTrue(output.starts(with: "\u{1B}[<64;".utf8))
            render(1)
            XCTAssertEqual(controller.finishRedraw(state: &state, config: config, reader: surface), .consume)
            XCTAssertEqual(controller.yankText(state, reader: surface),
                           (1...23).map { "reply \($0)" }.joined(separator: "\n"))
            XCTAssertTrue(remote.feed(Data("\u{1B}[?1000l".utf8)))
            XCTAssertFalse(surface.canReportAgentScroll)
        }
    }

    private struct State {
        let grid: String
        let cursor: CGPoint
        let history: String
    }

    private func state(_ view: TerminalSurfaceView) throws -> State {
        let surface = try XCTUnwrap(view.surface)
        let size = ghostty_surface_size(surface)
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let grid = try XCTUnwrap(view.readText(startRow: 0, startCol: 0, endRow: Int(size.rows) - 1,
                                               endCol: Int(size.columns) - 1))
        let history = try XCTUnwrap(view.readText(startRow: 0, startCol: 0, endRow: Int(UInt32.max),
            endCol: Int(size.columns) - 1, pointTag: GHOSTTY_POINT_SCREEN))
        return State(grid: grid, cursor: CGPoint(x: x, y: y), history: history)
    }

    #if DEBUG
    func testNativeClipboardAccessUsesResolvedConfig() async throws {
        try withApp { _ in
            let root = URL(filePath: try XCTUnwrap(DaemonMode.fixtureRoot))
            let file = root.appendingPathComponent("ghostty.conf")
            try Data("clipboard-read = deny\nclipboard-write = ask\n".utf8).write(to: file)
            let config = try XCTUnwrap(ghostty_config_new())
            defer { ghostty_config_free(config) }
            ghostty_config_load_file(config, file.path)
            ghostty_config_finalize(config)
            XCTAssertEqual(GhosttyClipboard.AccessKey.read.value(in: config), "deny")
            XCTAssertEqual(GhosttyClipboard.AccessKey.write.value(in: config), "ask")
        }
    }

    func testRemoteSelectionCopiesLocallyWithoutReplayingProgramWrites() async throws {
        try withApp(clipboard: true) { app in
            let board = TerminalSurfaceView.pasteboard
            guard DaemonMode.fixtureRoot != nil, board.name != .general else { return XCTFail("Private board required") }
            board.clearContents()
            board.setString("unchanged", forType: .string)
            defer { board.releaseGlobally() }
            let selected = try view(app, snapshot(), progressive: false)
            defer { selected.tearDownSurface() }
            let native = try XCTUnwrap(selected.remote)
            XCTAssertTrue(native.feed(Data([0xAC]) + Data("\u{1B}]52;c;YQ==\u{07}".utf8)))
            ghostty_app_tick(app)
            XCTAssertEqual(board.string(forType: .string), "unchanged")
            selected.selectAll(nil)
            let action = "copy_to_clipboard"
            XCTAssertTrue(ghostty_surface_binding_action(native.surface, action, UInt(action.utf8.count)))
            XCTAssertTrue(board.string(forType: .string)?.contains("row-10024") == true)
        }
    }
    #endif

    func testReadyThenLiveThenHistory() async throws {
        try withApp { app in
            let bytes = try snapshot()
            let complete = try view(app, bytes, progressive: false)
            let restoring = try view(app, bytes, progressive: true)
            defer { complete.tearDownSurface(); restoring.tearDownSurface() }
            let full = try state(complete)
            let firstFrame = try state(restoring)
            XCTAssertEqual(firstFrame.grid, full.grid)
            XCTAssertLessThan(firstFrame.history.count, full.history.count)
            let native = try XCTUnwrap(restoring.remote)
            let live = Data([0xAC]) + Data((image("AP8A") + "\r\nlive").utf8)
            XCTAssertTrue(native.feed(live))
            XCTAssertTrue(complete.remote?.feed(live) == true)
            var staleImageWrites = 0, discardedImages = 0
            while native.historyPending {
                let step = try native.advanceHistory()
                if case .image(let bytes) = step {
                    if bytes == 0 { discardedImages += 1 } else { staleImageWrites += 1 }
                }
            }
            let final = try state(restoring)
            let reference = try state(complete)
            XCTAssertEqual(final.cursor, reference.cursor)
            XCTAssertEqual(final.history, reference.history)
            XCTAssertTrue(final.history.contains("row-10024€\nlive"))
            XCTAssertEqual(discardedImages, 1)
            XCTAssertEqual(staleImageWrites, 0)
        }
    }

    func testResizeDropsIncompatiblePagesAndFinishes() async throws {
        try withApp { app in
            let restoring = try view(app, snapshot(), progressive: true)
            defer { restoring.tearDownSurface() }
            let native = try XCTUnwrap(restoring.remote)
            guard case .page(let rows) = try native.advanceHistory() else { return XCTFail() }
            XCTAssertGreaterThan(rows, 0)
            XCTAssertTrue(native.resize(columns: 90, rows: 24, pixelWidth: 900, pixelHeight: 480))
            XCTAssertTrue(native.feed(Data([0xac])))
            var discarded = 0, received = 0
            while native.historyPending {
                switch try native.advanceHistory() {
                case .page(let count):
                    XCTAssertEqual(count, 0)
                    discarded += 1
                case .image(let count): received += count
                case .finish: break
                }
            }
            XCTAssertGreaterThan(discarded, 0)
            XCTAssertEqual(received, 3)
            let final = try state(restoring)
            XCTAssertTrue(final.grid.contains("row-10024€"))
            let retained = final.history.split(separator: "\n")
            XCTAssertLessThan(retained.count, 10_024)
            let selected = try view(app, snapshot(), progressive: PaneDisplay.progressive)
            defer { selected.tearDownSurface() }
            let chosen = try XCTUnwrap(selected.remote)
            XCTAssertTrue(chosen.resize(columns: 90, rows: 24, pixelWidth: 900, pixelHeight: 480))
            XCTAssertTrue(chosen.feed(Data([0xac])))
            while chosen.historyPending { try chosen.advanceHistory() }
            let resized = try state(selected)
            XCTAssertEqual(resized.history.split(separator: "\n").count, 10_024)
            XCTAssertEqual(resized.grid, final.grid)
            XCTAssertTrue(retained.dropLast().enumerated().allSatisfy { index, line in
                line == "row-\(10_025 - retained.count + index)"
            })
        }
    }

    func testCoalescesProposalsUntilFinish() async throws {
        try withApp { app in
            let bytes = try snapshot()
            var proposals = [GridSize](), reference = [GridSize]()
            let restoring = try view(app, bytes, progressive: true, geometry: { proposals.append($0) })
            let complete = try view(app, bytes, progressive: false, geometry: { reference.append($0) })
            defer { complete.tearDownSurface(); restoring.tearDownSurface() }
            ghostty_surface_set_size(try XCTUnwrap(complete.surface), 1000, 600)
            let native = try XCTUnwrap(restoring.remote)
            ghostty_surface_set_size(native.surface, 950, 600)
            ghostty_surface_set_size(native.surface, 1000, 600)
            XCTAssertTrue(proposals.isEmpty)
            while native.historyPending { try native.advanceHistory() }
            XCTAssertEqual(proposals.count, 1)
            XCTAssertEqual(proposals, reference)
            XCTAssertEqual(try state(restoring).history.split(separator: "\n").count, 10_024)
        }
    }

    func testRejectsTruncatedOrTrailingHistory() async throws {
        try withApp { app in
            let bytes = try snapshot()
            for damaged in [bytes.dropLast(), bytes + [0]] {
                let restoring = try view(app, damaged, progressive: true)
                defer { restoring.tearDownSurface() }
                let native = try XCTUnwrap(restoring.remote)
                XCTAssertThrowsError(try {
                    while native.historyPending { try native.advanceHistory() }
                }())
                XCTAssertThrowsError(try native.advanceHistory())
            }
        }
    }

    func testProductionGatePreservesLiveScrollbackErase() async throws {
        try withApp { app in
            let bytes = try snapshot()
            let complete = try view(app, bytes, progressive: false)
            let restoring = try view(app, bytes, progressive: true)
            defer { complete.tearDownSurface(); restoring.tearDownSurface() }
            let native = try XCTUnwrap(restoring.remote)
            try native.advanceHistory()
            let clear = Data([0xac]) + Data("\u{1b}[3J".utf8)
            XCTAssertTrue(native.feed(clear))
            XCTAssertTrue(complete.remote?.feed(clear) == true)
            while native.historyPending { try native.advanceHistory() }
            let final = try state(restoring)
            let reference = try state(complete)
            if final.history != reference.history {
                XCTAssertFalse(PaneDisplay.progressive, "Live erase must not restore older pages")
            }
            let production = try view(app, bytes, progressive: PaneDisplay.progressive)
            defer { production.tearDownSurface() }
            let chosen = try XCTUnwrap(production.remote)
            if chosen.historyPending { try chosen.advanceHistory() }
            XCTAssertTrue(chosen.feed(clear))
            while chosen.historyPending { try chosen.advanceHistory() }
            let selected = try state(production)
            XCTAssertEqual(selected.history, reference.history)
            XCTAssertEqual(selected.history, selected.grid)
            XCTAssertFalse(selected.history.contains("row-1\n"))
        }
    }
}
