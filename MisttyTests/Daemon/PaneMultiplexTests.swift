import Darwin
@testable import Mistty
import MisttyShared
import XCTest

final class PaneMultiplexTests: HeadlessCLIFixture {
    private typealias Channel = AttachmentChannel<GUIControl, DaemonControl>
    private var channel: Channel!
    private var attachment: UUID!
    private var state = WorkspaceState()
    private var snapshotSize = 0
    private var configRevision: UInt64 = 0

    func testAttachmentRefreshesDetachedConfigBeforeFirstSnapshot() throws {
        let paths = try startPane()
        let file = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try connect(paths)
        defer { channel.disconnect() }
        let original = try XCTUnwrap(state.activePane?.identity)
        func reattach(_ contents: String) throws {
            channel.disconnect()
            try contents.write(to: file, atomically: true, encoding: .utf8)
            try connect(paths)
            XCTAssertEqual(state.activePane?.identity, original)
        }
        let changed = "scrollback_lines = 0\n[[popup]]\nname = 'after'\ncommand = '/bin/cat'\n"
        try reattach(changed)
        _ = try cuts([original])
        XCTAssertEqual(configRevision, 1)
        try cli(paths, ["popup", "toggle", "after"])
        try reattach(changed)
        _ = try cuts([original])
        XCTAssertEqual(configRevision, 1)
        try reattach("[broken")
        guard case .control(.reloadFailed) = try next() else { return XCTFail("Expected invalid config warning") }
        try cli(paths, ["popup", "toggle", "after"])
        _ = try cuts([original])
        XCTAssertEqual(configRevision, 1)
    }

    private func open(_ paths: DaemonPaths) throws -> (FileHandle, Welcome) {
        let fd = UnixSocket.connect(path: paths.gui)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: try JSONEncoder().encode(Hello(role: .gui))))
        let bytes = try XCTUnwrap(UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 3))
        return (socket, try XCTUnwrap(JSONDecoder().decode(Handshake.Reply.self, from: bytes).welcome))
    }

    private func connect(_ paths: DaemonPaths) throws {
        let (welcome, socket) = try connectGUI(paths)
        attachment = try XCTUnwrap(welcome.attachment)
        channel = try Channel(socket: socket)
        guard case .control(.snapshot(let snapshot)) = try channel.read(deadline: .now() + 3) else {
            throw DaemonFixture.Failure.missingFrame
        }
        state = snapshot.state
    }

    private func send(_ request: GUIControl) {
        XCTAssertTrue(channel.enqueue(.control(request)))
    }

    private func send(_ cursor: PaneCursor, _ kind: PaneFrame.Kind, _ text: String = "") {
        XCTAssertTrue(channel.enqueue(.pane(PaneFrame(cursor: cursor, kind: kind, bytes: Data(text.utf8)))))
    }

    private func next() throws -> AttachmentFrame<DaemonControl> {
        let frame = try channel.read(deadline: .now() + 3)
        if case .control(.change(let change)) = frame { state = change.state }
        return frame
    }

    private func cuts(_ panes: [PaneIdentity]) throws -> [PaneIdentity: PaneCursor] {
        let generations = Dictionary(uniqueKeysWithValues: panes.map { ($0, UUID()) })
        for pane in panes { send(.subscribe(pane, generation: generations[pane]!)) }
        var active: PaneCursor?
        var result = [PaneIdentity: PaneCursor]()
        var size = 0
        var offset = 0
        while result.count < panes.count {
            guard case .pane(let frame) = try next() else { continue }
            let cursor = frame.cursor
            switch frame.kind {
            case .published:
                XCTAssertNil(active)
                XCTAssertEqual(generations[cursor.pane], cursor.generation)
                active = cursor
            case .snapshotHeader(_, let revision, let count):
                configRevision = revision
                snapshotSize = count
                XCTAssertEqual(active, cursor)
                size = count
                offset = 0
            case .snapshotChunk(let start):
                XCTAssertEqual(active, cursor)
                XCTAssertEqual(offset, start)
                offset += frame.bytes.count
            case .snapshotEnd(let token):
                XCTAssertEqual(active, cursor)
                XCTAssertEqual(offset, size)
                XCTAssertGreaterThan(size, 0)
                send(cursor, .ready(attachment: attachment, token: token))
                result[cursor.pane] = cursor
                active = nil
            case .output: continue
            default: throw DaemonFixture.Failure.missingFrame
            }
        }
        return result
    }

    private func create(_ paths: DaemonPaths, script: String = #"stty -echo; echo loaded; cat"#) throws {
        try cli(paths, ["session", "create", "--exec", "sh -c '\(script)'"])
        _ = try grid(paths, containing: "loaded")
    }

    func testInputImmediatelyBeforeHideReachesOnlyOriginalJob() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "loaded";
        expect("q");
        print "\e]52;c;?\a";
        expect("\e]52;c;\a");
        expect("end\r");
        print "committed";
        expect("fresh");
        print "only-fresh";
        sleep 10;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        send(cut, .input(attachment: attachment), "q")
        while true {
            if case .control(.clipboard(.request)) = try next() { break }
        }
        for part in ["en", "d", "\r"] { send(cut, .input(attachment: attachment), part) }
        send(.unsubscribe(pane, generation: cut.generation))
        send(cut, .input(attachment: attachment), "stale")
        _ = try grid(paths, containing: "committed")
        let current = try XCTUnwrap(cuts([pane])[pane])
        send(current, .input(attachment: attachment), "fresh")
        try output(current, containing: "only-fresh")
    }

    func testOrderedCutsAndReveal() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try create(paths)
        try create(paths)
        try connect(paths)
        defer { channel.disconnect() }
        let panes = state.panes.map(\.identity)
        XCTAssertEqual(panes.count, 2)
        let cursors = try cuts(panes)
        let pane = panes[1]
        let first = try XCTUnwrap(cursors[pane])
        let grid = GridSize(columns: 101, rows: 31, pixelWidth: 900, pixelHeight: 540)
        send(first, .resize(attachment: attachment, size: grid))
        var resized = false
        while !resized || state.panes[1].size != grid {
            if case .pane(let frame) = try next() {
                XCTAssertEqual(frame.cursor, first.at(first.sequence + 1))
                XCTAssertEqual(frame.kind, .geometry(grid))
                resized = true
            }
        }
        send(.unsubscribe(pane, generation: first.generation))
        send(.resync)
        while true { if case .control(.snapshot) = try next() { break } }
        try cli(paths, ["pane", "run-command", "hidden"])
        _ = try self.grid(paths, containing: "hidden")
        let second = try XCTUnwrap(cuts([pane])[pane])
        XCTAssertGreaterThan(second.sequence, first.sequence + 1)
        XCTAssertNotEqual(second.generation, first.generation)
        send(first, .input(attachment: attachment), "stale\n")
        send(second, .input(attachment: UUID()), "wrong\n")
        send(second, .input(attachment: attachment), "fresh\n")
        let value = try self.grid(paths, containing: "fresh")
        XCTAssertFalse(value.contains("stale"))
        XCTAssertFalse(value.contains("wrong"))
        XCTAssertTrue(value.contains("hidden"))
    }

    func testDetachedTerminalColorsAndOverridesSurviveReload() throws {
        let paths = try start()
        let home = URL(filePath: paths.directory)
        let config = home.appendingPathComponent(".config/mistty/config.toml")
        let theme = home.appendingPathComponent("Mistty.app/Contents/Resources/ghostty/themes/Test Light")
        for file in [config, theme] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try "background = #ffeecc\nforeground = #123456\npalette = 3=#112233\n"
            .write(to: theme, atomically: true, encoding: .utf8)
        try """
        [ghostty]
        theme = 'dark:Missing,light:Test Light'
        window-theme = 'light'
        foreground = '#456789'
        palette-generate = true
        palette = ['17=#112233']
        """.write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"])
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "\e[?996n\e]10;?\e\\\e]11;?\e\\\e]4;3;?\e\\\e]4;17;?\e\\";
        expect("\e[?997;2n");
        expect("\e]10;rgb:4545/6767/8989\e\\");
        expect("\e]11;rgb:ffff/eeee/cccc\e\\");
        expect("\e]4;3;rgb:1111/2222/3333\e\\");
        expect("\e]4;17;rgb:1111/2222/3333\e\\");
        print "\e]11;#123456\e\\loaded";
        expect("x");
        print "\e]11;?\e\\\e]111\e\\\e]11;?\e\\";
        expect("\e]11;rgb:1212/3434/5656\e\\\e]11;rgb:2828/2c2c/3434\e\\");
        print "reset-ok";
        sleep 10;
        """#)
        try "".write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"])
        try cli(paths, ["pane", "send-keys", "x", "--pane", "1"])
        _ = try grid(paths, containing: "reset-ok")
    }

    func testReloadFailureRetainsPolicy() throws {
        let paths = try start()
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try cli(paths, ["window", "create"])
        try create(paths)
        try "[[popup]]\nname = 'mux'\ncommand = 'cat'\n".write(to: config, atomically: true, encoding: .utf8)
        try cli(paths, ["config", "reload"])
        try Data([0xff]).write(to: config)
        try cli(paths, ["config", "reload"], status: 1)
        try cli(paths, ["popup", "toggle", "mux"])
    }

    private func perl(_ paths: DaemonPaths, _ body: String) throws {
        let preamble = #"""
        $| = 1;
        system("/bin/stty", "raw", "-echo") == 0 or die;
        sub expect {
            my ($s) = @_;
            my $got = "";
            while (length($got) < length($s)) {
                sysread(STDIN, $got, length($s) - length($got), length($got)) or die;
            }
            die unless $got eq $s;
        }
        """#
        try cli(paths, ["session", "create", "--exec", "/usr/bin/perl -e '\(preamble)\n\(body)'"])
        _ = try grid(paths, containing: "loaded")
    }

    private func output(_ cursor: PaneCursor, containing text: String) throws {
        var buffer = Data()
        while buffer.range(of: Data(text.utf8)) == nil {
            if case .pane(let frame) = try next(), frame.cursor.generation == cursor.generation {
                XCTAssertEqual(frame.kind, .output)
                buffer.append(frame.bytes)
            }
        }
    }

    func testClipboardWaitAndLateReplyDoNotBlockAnotherPane() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "loaded";
        expect("Q");
        print "\e]52;c;?\a";
        expect("\e]52;c;\a");
        print "denied";
        expect("Q");
        print "\e]52;c;?\a";
        expect("\e]52;c;\a");
        print "finished";
        sleep 20;
        """#)
        try create(paths)
        try connect(paths)
        defer { channel.disconnect() }
        let first = state.panes[0].identity
        let second = state.panes[1].identity
        let cut = try XCTUnwrap(cuts([first])[first])
        func prompt() throws -> ClipboardRequest {
            send(cut, .input(attachment: attachment), "Q")
            while true {
                if case .control(.clipboard(.request(let request))) = try next() { return request }
            }
        }
        let pending = try prompt()
        let other = try XCTUnwrap(cuts([second])[second])
        send(other, .input(attachment: attachment), "alive\n")
        try output(other, containing: "alive")
        send(.clipboard(ClipboardReply(pending, .deny)))
        try output(cut, containing: "denied")
        let late = try prompt()
        send(.unsubscribe(first, generation: cut.generation))
        send(.clipboard(ClipboardReply(late, .allow(text: Data("late".utf8), available: true, persistence: .once))))
        while true {
            if case .control(.clipboard(.finished(let key, let accepted))) = try next(), key == late.key {
                XCTAssertFalse(accepted)
                break
            }
        }
        let hidden = try call(paths, ["pane", "get-text", "--pane", "\(first.id)"], as: GetTextResponse.self)
        XCTAssertTrue(hidden.text.contains("finished"))
    }

    func testKeyboardPasteFocusReviewAndPolicy() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "\e[?1004h\e[?2004h\e[>1u\e]9;notice\aloaded";
        expect("\e[I\e[97u\e[200~test\e[201~");
        print "\e[?2004lplain";
        expect("abc\e[O");
        print "unfocused";
        sleep 20;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane)
        XCTAssertTrue(pane.attention.unread)
        send(.focus(pane.identity, through: pane.attention.sequence))
        send(.resync)
        guard case .control(.snapshot(let snapshot)) = try next() else { return XCTFail("Expected snapshot") }
        XCTAssertEqual(snapshot.state.activePane?.attention.unread, true)
        let cut = try XCTUnwrap(cuts([pane.identity])[pane.identity])
        send(.focus(pane.identity, through: pane.attention.sequence))
        send(cut, .input(attachment: attachment), "\u{1b}[97u")
        send(cut, .paste(attachment: attachment), "test")
        try output(cut, containing: "plain")
        while state.activePane?.attention.unread == true { _ = try next() }
        send(cut, .paste(attachment: attachment), "abc")
        send(.focus(nil, through: 0))
        try output(cut, containing: "unfocused")
        try cli(paths, ["config", "reload"])
        guard case .control(.reloaded(0)) = try next() else { return XCTFail("Unchanged policy restarted pane") }
    }

    func testFocusChangesPrecedeBackToBackKeys() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "\e[?1004hloaded";
        for (1..6) { expect("\e[IF\e[OB"); }
        print "ordered";
        sleep 20;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        for _ in 1...6 {
            send(.focus(pane, through: 0))
            send(cut, .input(attachment: attachment), "F")
            send(.focus(nil, through: 0))
            send(cut, .input(attachment: attachment), "B")
        }
        try output(cut, containing: "ordered")
    }

    func testViewportFallsBackOnTimeoutAndUnsubscribe() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try create(paths)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        send(.resync)
        while true { if case .control(.snapshot) = try next() { break } }
        func requestText(_ respond: (UUID) -> Void) throws -> String {
            let fd = UnixSocket.connect(path: paths.cli)
            guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
            defer { close(fd) }
            let body = Data(#"{"v":1,"method":"getText","paneId":0}"#.utf8)
            XCTAssertTrue(UnixSocket.sendFrame(fd: fd, payload: body))
            guard case .control(.viewport(let id, let cursor)) = try next() else {
                throw DaemonFixture.Failure.missingFrame
            }
            XCTAssertEqual(cursor, cut)
            respond(id)
            let reply = try XCTUnwrap(UnixSocket.receiveFrame(fd: fd, maxSize: 65536, deadline: .now() + 2))
            XCTAssertEqual(reply.first, 0)
            return try JSONDecoder().decode(GetTextResponse.self, from: reply.dropFirst()).text
        }
        XCTAssertEqual(try requestText { send(.viewport($0, cut, "scrolled")) }, "scrolled")
        XCTAssertTrue(try requestText { send(.viewport($0, cut.at(cut.sequence + 1), "wrong")) }.contains("loaded"))
        XCTAssertTrue(try requestText {
            send(.unsubscribe(pane, generation: cut.generation))
            send(.viewport($0, cut, "late"))
        }.contains("loaded"))
    }

    func testUIAndClipboardReloadPreserveLiveStream() throws {
        let paths = try start()
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "loaded";
        expect("a");
        print "ui-ok";
        expect("b");
        print "\e]52;c;?\a";
        expect("\e]52;c;\a");
        print "clipboard-ok";
        sleep 10;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        for (contents, key, marker) in [
            ("sidebar_visible = false", "a", "ui-ok"),
            ("[ghostty]\nclipboard-read = 'deny'", "b", "clipboard-ok")
        ] {
            try contents.write(to: config, atomically: true, encoding: .utf8)
            send(.reload)
            guard case .control(.reloaded(0)) = try next() else { return XCTFail("Unexpected terminal reset") }
            send(cut, .input(attachment: attachment), key)
            try output(cut, containing: marker)
        }
    }

    func testReloadClearsDisabledScrollbackBeforeNewCut() throws {
        let paths = try start()
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try cli(paths, ["window", "create"])
        try create(paths, script: "stty -echo; seq 1 5000; echo loaded; cat")
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        let before = snapshotSize
        try "scrollback_lines = 0".write(to: config, atomically: true, encoding: .utf8)
        send(.reload)
        while true {
            if case .pane(let frame) = try next(), frame.kind == .policy(revision: 1) { break }
        }
        send(.unsubscribe(pane, generation: cut.generation))
        _ = try cuts([pane])
        XCTAssertEqual(configRevision, 1)
        XCTAssertLessThan(snapshotSize, before)
    }

    @MainActor
    func testClientSwitchesGenerationAndRelaysReload() async throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try create(paths)
        let (socket, welcome) = try open(paths)
        let id = try XCTUnwrap(welcome.attachment)
        let client = DaemonClient()
        let replica = WorkspaceReplica()
        try await client.attach(welcome: welcome, connection: socket, replica: replica)
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            client.disconnect()
        }
        defer { timeout.cancel(); client.disconnect() }
        let pane = try XCTUnwrap(replica.state.activePane?.identity)
        var previous: PaneCursor?
        var reload: UInt64?
        client.onReload = { reload = $0 }
        let config = URL(filePath: paths.directory).appendingPathComponent(".config/mistty/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        for limit in [500, 200] {
            let stream = try await client.subscribe(pane)
            var cursor: PaneCursor?
            var received = false
            for try await frame in stream {
                switch frame.kind {
                case .published:
                    cursor = frame.cursor
                    XCTAssertNotEqual(cursor?.generation, previous?.generation)
                case .snapshotEnd(let token):
                    let cut = try XCTUnwrap(cursor)
                    XCTAssertTrue(client.send(PaneFrame(cursor: cut, kind: .ready(attachment: id, token: token))))
                    try await client.flushReady()
                    client.reportFocus(pane, through: 0)
                    if let previous {
                        XCTAssertFalse(client.send(PaneFrame(cursor: previous, kind: .input(attachment: id),
                                                              bytes: Data("wrong\n".utf8))))
                    }
                    XCTAssertTrue(client.send(PaneFrame(cursor: cut, kind: .input(attachment: id),
                                                        bytes: Data("value\n".utf8))))
                    try "scrollback_lines = \(limit)".write(to: config, atomically: true, encoding: .utf8)
                    client.reloadConfig()
                case .policy:
                    received = true
                case .output:
                    XCTAssertFalse(String(decoding: frame.bytes, as: UTF8.self).contains("wrong"))
                default: break
                }
                if received { break }
            }
            XCTAssertTrue(received)
            previous = cursor
            client.unsubscribe(pane)
        }
        while reload != 2 && replica.isAttached { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(reload, 2)
        XCTAssertTrue(replica.isReady)
    }

    func testMetadataBurstCoalescesTitleChanges() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try perl(paths, #"""
        print "loaded";
        expect("Q");
        print join("", map { "\e]2;title$_\a" } 1..250);
        sleep 20;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let pane = try XCTUnwrap(state.activePane?.identity)
        let cut = try XCTUnwrap(cuts([pane])[pane])
        send(cut, .input(attachment: attachment), "Q")
        var changes = 0
        while state.activePane?.processTitle != "title250" {
            if case .control(.change) = try next() { changes += 1 }
        }
        XCTAssertLessThan(changes, 16)
    }

    func testSlowReaderOverflowsOnePaneThenPeerStillAcceptsInput() throws {
        let paths = try start()
        try cli(paths, ["window", "create"])
        try create(paths)
        try perl(paths, #"""
        print "\e[?1004hloaded";
        expect("\e[I");
        print "focused";
        expect("Q");
        print "\r" x (16 * 1024 * 1024);
        print "\e]9;missed\adrained";
        expect("\e[O");
        print "blurred";
        sleep 20;
        """#)
        try connect(paths)
        defer { channel.disconnect() }
        let panes = state.panes.map(\.identity)
        let cuts = try cuts(panes)
        let busy = try XCTUnwrap(cuts[panes[1]])
        let other = try XCTUnwrap(cuts[panes[0]])
        send(.focus(busy.pane, through: 0))
        try output(busy, containing: "focused")
        send(busy, .input(attachment: attachment), "Q")
        _ = try grid(paths, containing: "drained")
        send(other, .input(attachment: attachment), "alive\n")
        var overflow = false
        var alive = false
        while !overflow || !alive {
            guard case .pane(let frame) = try next() else { continue }
            if frame.cursor == busy, frame.kind == .resync(.overflow) { overflow = true }
            if frame.cursor.pane == other.pane, frame.bytes.range(of: Data("alive".utf8)) != nil { alive = true }
        }
        _ = try grid(paths, containing: "blurred")
        send(.resync)
        while true {
            if case .control(.snapshot(let snapshot)) = try next() {
                XCTAssertEqual(snapshot.state.activePane?.attention.unread, true)
                break
            }
        }
    }
}
