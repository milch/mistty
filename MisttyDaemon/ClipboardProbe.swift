#if DEBUG
import Foundation
import MisttyDaemonCore
import MisttyShared
import os

extension RegistryProbe {
    func clipboard() async throws -> Data {
        let handshake = Handshake()
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let broker = ClipboardBroker(handshake: handshake, now: { clock.withLock { $0 } })
        let first = try handshake.negotiate(Hello(role: .gui)).attachment!
        let pane = PaneIdentity(id: 1)
        broker.bind(pane, session: 1)
        let pending = OSAllocatedUnfairLock<ClipboardRequest?>(initialState: nil)
        broker.attach(first) { event in
            if case .request(let request) = event {
                pending.withLock { $0 = request }
            }
            return true
        }

        func start(_ id: PaneIdentity, script: String) throws -> PaneWorker {
            let preamble = #"""
            $| = 1;
            system('/bin/stty', 'raw', '-echo') == 0 or die;
            sub take {
                my ($n) = @_;
                my $s = '';
                while (length($s) < $n) { sysread(STDIN, $s, $n - length($s), length($s)) or die }
                return $s;
            }
            sub expect {
                my ($s) = @_;
                die unless take(length($s)) eq $s;
            }
            sub osc {
                my $s = '';
                while ($s !~ /\e\\$/) { $s .= take(1); die if length($s) > 512 }
                return $s;
            }
            """#
            return try PaneWorker(argv: ["/usr/bin/perl", "-e", preamble + "\n" + script],
                                  cwd: root, env: ["HOME": root.path, "PATH": "/usr/bin:/bin"],
                                  size: GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480),
                                  epoch: handshake.epoch, identity: id, handshake: handshake, clipboard: broker,
                                  policy: try DaemonConfig(home: root).terminal) { _ in }
        }
        func wait(_ worker: PaneWorker, _ text: String) throws {
            let until = ContinuousClock.now + .seconds(1)
            while try !worker.text().contains(text) {
                if ContinuousClock.now > until { throw POSIXError(.ETIMEDOUT) }
                usleep(1000)
            }
        }
        let worker = try start(pane, script: #"""
        print "\e]52;c;?\a";
        expect("\e]52;c;\aQ");
        print "denied queued";
        expect("D");
        print "\e]52;c;?\a";
        expect("\e]52;c;\a");
        print "detached";
        expect("A");
        print "\e]52;c;YQ==\a\e]52;c;?\a";
        expect("\e]52;c;Yg==\a");
        print "osc52\e]5522;type=write:id=c\e\\\e]5522;type=wdata:mime=dGV4dC9wbGFpbg==;YQ==\e\\\e]5522;type=wdata\e\\";
        expect("\e]5522;type=write:status=DONE:id=c\e\\");
        print "\e]5522;type=read:id=r;dGV4dC9wbGFpbg==\e\\";
        die unless osc() =~ /status=OK/ && osc() =~ /;Yg==/ && osc() =~ /status=DONE/;
        print "kitty\e[?1004h";
        expect("\e[I\e[O");
        print "focus\e[?2004h";
        expect("\e[200~test\e[201~");
        print "\e[?5522hbracketed";
        for my $i (1..3) {
            my $ok = osc();
            die unless $ok =~ m{:pw=([A-Za-z0-9+/=]+)};
            my $pw = $1;
            osc(); osc();
            if ($i == 2) { print "hidden"; expect("H"); }
            if ($i == 3) { print "granted"; expect("C"); }
            print "\e]5522;type=read:pw=$pw:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\e\\";
            if ($i == 1) {
                die unless osc() =~ /status=OK/ && osc() =~ /;dGVzdA==/ && osc() =~ /status=DONE/;
                print "paste";
            } elsif ($i == 2) {
                die unless osc() =~ /status=OK/;
                my $fresh = osc() =~ /;Yg==/;
                die unless osc() =~ /status=DONE/;
                print $fresh ? "rechecked" : "leaked";
                print "revealed";
            } else {
                print osc() =~ /status=EPERM/ ? "revoked" : "leaked";
            }
        }
        sleep 10;
        """#)
        defer { worker.close() }
        let end = ContinuousClock.now + .seconds(1)
        while pending.withLock({ $0 == nil }), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        guard let request = pending.withLock({ $0 })
        else { throw POSIXError(.ETIMEDOUT) }
        let input = Task { try await worker.enqueueInput(Data("Q".utf8)) }
        let other = try start(PaneIdentity(id: 2), script: #"""
        print "\e[5n";
        expect("\e[0n");
        print "query";
        sleep 10;
        """#)
        defer { other.close() }
        try wait(other, "query")
        broker.cancel(attachment: first)
        handshake.revoke(first)
        try await input.value
        try wait(worker, "queued")
        let denied = try worker.text().components(separatedBy: "denied").count - 1
        let late = broker.reply(ClipboardReply(request, .allow(text: Data(), available: false, persistence: .session)))
        try worker.write(Data("D".utf8))
        try wait(worker, "detached")

        let second = try handshake.negotiate(Hello(role: .gui)).attachment!
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let reader = DispatchQueue(label: "mistty.fixture.control")
        broker.attach(second) { [weak broker] event in
            guard let broker, case .request(let request) = event else { return true }
            guard request.key.process.pid == worker.pid, request.key.pane == pane else { return false }
            let reply: ClipboardReply
            switch request.operation {
            case .write(let data):
                if data == Data("a".utf8) { writes.withLock { $0 += 1 } }
                reply = ClipboardReply(request, .allow(text: nil, available: false, persistence: .once))
            case .read:
                reply = ClipboardReply(request, .allow(text: Data("b".utf8), available: false, persistence: .once))
            }
            guard let bytes = try? JSONEncoder().encode(reply),
                  let value = try? JSONDecoder().decode(ClipboardReply.self, from: bytes) else { return false }
            reader.async { _ = broker.reply(value) }
            return true
        }
        try worker.write(Data("A".utf8))
        try wait(worker, "kitty")
        worker.focus(true, attachment: second)
        worker.focus(true, attachment: second)
        worker.focus(false, attachment: second)
        try wait(worker, "focus")
        func subscribe() throws -> (PaneSubscription, SnapshotCut) {
            let stream = PaneSubscription()
            let cut = try worker.subscribe(generation: UUID(), to: stream)
            while let bytes = stream.nextFrame() {
                if case .snapshotEnd(let token) = try PaneFrame(payload: bytes).kind {
                    try worker.receive(PaneFrame(cursor: cut.cursor, kind: .ready(attachment: second, token: token)),
                                       from: stream, attachment: second)
                    break
                }
            }
            return (stream, cut)
        }
        let (stream, cut) = try subscribe()
        for marker in ["bracketed", "paste", "hidden"] {
            try worker.receive(PaneFrame(cursor: cut.cursor, kind: .paste(attachment: second), bytes: Data("test".utf8)),
                               from: stream, attachment: second)
            try wait(worker, marker)
        }
        worker.unsubscribe(stream)
        let (revealed, next) = try subscribe()
        try worker.write(Data("H".utf8))
        try wait(worker, "revealed")
        try worker.receive(PaneFrame(cursor: next.cursor, kind: .paste(attachment: second), bytes: Data("test".utf8)),
                           from: revealed, attachment: second)
        try wait(worker, "granted")
        var group = worker.foregroundGroup()
        let changed = broker.handle(.read(text: true, list: false), pane: pane,
                                    attachment: second, granted: false) {
            defer { group = other.foregroundGroup() }
            return ClipboardProcess(group: group)
        } == .deny && group == other.foregroundGroup()
        broker.cancel(attachment: second)
        handshake.revoke(second)
        let third = try handshake.negotiate(Hello(role: .gui)).attachment!
        broker.attach(third) { [weak broker] event in
            if case .request(let request) = event { return broker?.reply(ClipboardReply(request, .deny)) == true }
            return true
        }
        try worker.write(Data("C".utf8))
        try wait(worker, "revoked")
        let timeout = ClipboardRequest(attachment: third, pane: pane, session: 1, process: request.key.process,
                                       operation: .read(text: true, list: false))
        broker.attach(third) { [weak broker] event in
            guard case .request(let request) = event else { return false }
            return broker?.reply(ClipboardReply(request, .allow(text: Data(), available: false, persistence: .once))) == true
        }
        let full = broker.resolve(timeout, deadline: clock.withLock { $0 } + .seconds(1)) == .deny
        broker.attach(third) { _ in clock.withLock { $0 += .seconds(10) }; return true }
        let timedOut = broker.resolve(timeout, deadline: clock.withLock { $0 } + .seconds(1)) == .deny
            && !broker.reply(ClipboardReply(timeout, .deny))

        let guarded = PaneIdentity(id: 3)
        broker.bind(guarded, session: 1)
        let directory = root.appendingPathComponent(".config/mistty")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("clipboard-read = deny\n".utf8).write(to: directory.appendingPathComponent("ghostty.conf"))
        try Data("[ghostty]\nclipboard-write = \"deny\"\n".utf8).write(to: directory.appendingPathComponent("config.toml"))
        let forwarded = OSAllocatedUnfairLock(initialState: 0)
        broker.attach(third) { [weak broker] event in
            if case .request(let request) = event {
                forwarded.withLock { $0 += 1 }
                return broker?.reply(ClipboardReply(request, .deny)) == true
            }
            return true
        }
        let restricted = try start(guarded, script: #"""
        print "\e]52;c;YQ==\a\e]52;c;?\a";
        expect("\e]52;c;\a");
        print "\e]5522;type=write:id=w\e\\\e]5522;type=wdata:mime=dGV4dC9wbGFpbg==;YQ==\e\\\e]5522;type=wdata\e\\";
        die unless osc() =~ /status=EPERM/;
        print "\e]5522;type=read:id=r;dGV4dC9wbGFpbg==\e\\";
        die unless osc() =~ /status=EPERM/;
        my $pid = fork();
        die unless defined $pid;
        if (!$pid) {
            setpgrp(0, 0) or die;
            print "split-groups";
            sleep 3;
            exit;
        }
        expect("X");
        kill "TERM", $pid;
        waitpid($pid, 0);
        print "done";
        sleep 10;
        """#)
        defer { restricted.close() }
        try wait(restricted, "split-groups")
        let foreground = ClipboardProcess(group: restricted.foregroundGroup())?.pid == restricted.pid
        try restricted.write(Data("X".utf8))
        try wait(restricted, "done")
        let text = try worker.text()
        return try JSONSerialization.data(withJSONObject: [
            "decisions": Array(repeating: "deny", count: denied),
            "otherPane": ["completedQueries": try other.text().components(separatedBy: "query").count - 1],
            "lateReplyAccepted": late, "temporaryGrantSurvived": !text.contains("revoked"),
            "queuedInput": text.contains("queued"), "full": full, "timedOut": timedOut, "detached": text.contains("detached"),
            "changedJob": changed, "osc52": text.contains("osc52"), "kitty": text.contains("kitty") && writes.withLock { $0 == 2 },
            "blocked": forwarded.withLock { $0 == 0 }, "foreground": foreground,
            "rechecked": text.contains("rechecked"),
            "paste": text.contains("paste"), "focus": text.contains("focus"),
        ] as [String: Any])
    }
}
#endif
