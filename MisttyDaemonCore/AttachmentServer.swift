import Darwin
import Foundation
import MisttyShared
import os

public final class AttachmentServer: Sendable {
    final class Admission: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (clients: 0, retiring: false))

        func enter() -> Bool {
            state.withLock {
                guard !$0.retiring else { return false }
                $0.clients += 1
                return true
            }
        }

        func leave() { state.withLock { $0.clients -= 1 } }

        func reserveIdle() -> Bool {
            state.withLock {
                guard $0.clients == 0, !$0.retiring else { return false }
                $0.retiring = true
                return true
            }
        }

        func resume() { state.withLock { $0.retiring = false } }
    }

    private let admission = Admission()
    private let guiQueue = DispatchQueue(label: "misttyd.accept")
    private let guiClients = DispatchGroup()
    private let guiCapacity = DispatchSemaphore(value: 32)
    public typealias Session = @Sendable (Int32, Welcome) -> Void
    private let owner: SocketOwner
    private let handshake: Handshake
    private let session: Session
    private let workspace: WorkspaceService?
    private let cli: @Sendable (Int32) -> Void

    public convenience init(paths: DaemonPaths, handshake: Handshake = Handshake(),
                cli: @escaping @Sendable (Int32) -> Void,
                session: @escaping Session) throws {
        try self.init(owner: SocketOwner.acquire(paths: paths), handshake: handshake, cli: cli, session: session)
    }

    package convenience init(owner: SocketOwner, handshake: Handshake, cli: CLIService,
                             session: @escaping Session) throws {
        self.init(owner: owner, handshake: handshake, workspace: cli.workspace, cli: { fd in
            CLIRequest.serve(fd, timeoutMessage: "Daemon did not respond within 10s") { request, reply in
                Task {
                    do { reply(try await cli.handle(request), nil) }
                    catch { reply(nil, error) }
                }
            }
        }, session: session)
    }

    private init(owner: SocketOwner, handshake: Handshake, workspace: WorkspaceService? = nil,
                 cli: @escaping @Sendable (Int32) -> Void,
                 session: @escaping Session) {
        self.owner = owner
        self.workspace = workspace
        self.handshake = handshake
        self.cli = cli
        self.session = session
    }

    public func run(ready: () -> Void = {}) throws -> Never {
        let gui = try owner.listen(gui: true)
        let commands = try owner.listen(gui: false)
        guard fcntl(gui.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        let source = DispatchSource.makeReadSource(fileDescriptor: gui.fileDescriptor, queue: guiQueue)
        source.setEventHandler { [self] in drainGUI(gui) }
        source.activate()
        ready()
        withExtendedLifetime(source) { acceptCommands(commands) }
    }

    private func acceptCommands(_ commands: SocketOwner.Listener) -> Never {
        let capacity = DispatchSemaphore(value: 32)
        while true {
            let fd = accept(commands.fileDescriptor, nil, nil)
            if fd < 0 {
                if errno != EINTR { usleep(10_000) }
                continue
            }
            serveClient(fd, capacity: capacity, gui: nil)
        }
    }

    private func drainGUI(_ listener: SocketOwner.Listener) {
        while true {
            let fd = accept(listener.fileDescriptor, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            serveClient(fd, capacity: guiCapacity, gui: listener)
        }
    }

    private func serveClient(_ fd: Int32, capacity: DispatchSemaphore, gui: SocketOwner.Listener?) {
        var on: Int32 = 1
        guard UnixSocket.isSameUser(fd: fd), fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              capacity.wait(timeout: .now()) == .success else {
            close(fd)
            return
        }
        let admitted = admission.enter()
        DispatchQueue.global().async(group: gui == nil ? nil : guiClients) { [self] in
            defer {
                close(fd)
                if admitted { admission.leave() }
                capacity.signal()
            }
            if let gui { negotiate(fd, gui: gui, admitted: admitted) }
            else if admitted { cli(fd) }
        }
    }

    private func finishRetirement(_ gui: SocketOwner.Listener) -> Never {
        #if DEBUG
        pauseFixture("reserved")
        #endif
        let withdrawn = owner.withdrawEndpoints()
        guiQueue.sync { drainGUI(gui) }
        _ = guiClients.wait(timeout: .now() + 3)
        #if DEBUG
        pauseFixture("withdrawn")
        #endif
        exit(withdrawn ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    #if DEBUG
    private func pauseFixture(_ phase: String) {
        guard CommandLine.arguments.dropFirst().first == "--serve-fixture" else { return }
        let path = owner.paths.directory + "/" + phase
        guard rename(path + ".pause", path) == 0 else { return }
        let deadline = DispatchTime.now() + 5
        while access(path, F_OK) == 0 && DispatchTime.now() < deadline { usleep(10_000) }
    }
    #endif

    private func negotiate(_ fd: Int32, gui: SocketOwner.Listener, admitted: Bool) {
        guard let payload = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 2),
              let hello = try? JSONDecoder().decode(Hello.self, from: payload) else { return }
        let result: Result<Welcome, Handshake.Failure>
        do { result = .success(try handshake.negotiate(hello, admitting: admitted)) }
        catch { result = .failure(error) }
        defer {
            if case .success(let welcome) = result, let id = welcome.attachment {
                workspace?.clipboard.cancel(attachment: id)
                handshake.revoke(id)
                if let workspace { Task { await workspace.detached(id) } }
            }
        }
        if let workspace, hello.role == .probe, case .success = result {
            let done = DispatchSemaphore(value: 0)
            Task {
                defer { done.signal() }
                var reply = Handshake.Reply(result)
                do { reply.status = try await workspace.manage(stop: hello.stop) }
                catch { reply = Handshake.Reply(.failure(error as? Handshake.Failure ?? .shutdownFailed)) }
                let stopping = hello.stop != nil && reply.status != nil
                if stopping && !owner.withdrawEndpoints() {
                    reply = Handshake.Reply(.failure(.withdrawalFailed))
                }
                if let data = try? JSONEncoder().encode(reply) {
                    UnixSocket.sendFrame(fd: fd, payload: data)
                }
                if stopping { exit(EXIT_SUCCESS) }
            }
            done.wait()
            return
        }
        guard let response = try? JSONEncoder().encode(Handshake.Reply(result)),
              UnixSocket.sendFrame(fd: fd, payload: response),
              case .success(let welcome) = result, welcome.attachment != nil else { return }
        if let workspace, handshake.scheduleUpgrade(for: hello) {
            Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if await workspace.retireIfIdle(admission: admission) {
                        DispatchQueue.global().async { [self] in finishRetirement(gui) }
                        return
                    }
                }
            }
        }
        session(fd, welcome)
    }
}

extension AttachmentServer {
    public convenience init(paths: DaemonPaths, proofJob: @Sendable (UUID) throws -> PaneWorker) throws {
        let owner = try SocketOwner.acquire(paths: paths)
        let handshake = Handshake()
        let worker = try proofJob(handshake.epoch)
        self.init(owner: owner, handshake: handshake, cli: { _ in }) { fd, welcome in
            guard let attachment = welcome.attachment else { return }
            Self.stream(worker, fd: fd, attachment: attachment)
        }
    }

    private static func stream(_ worker: PaneWorker, fd: Int32, attachment: UUID) {
        let stream = PaneSubscription()
        let generation = UUID()
        let cursor: PaneCursor
        do {
            cursor = try worker.subscribe(generation: generation, to: stream).cursor
        } catch {
            let reason: PaneFrame.Reason
            switch error {
            case HeadlessTerminal.Failure.snapshotTooLarge: reason = .snapshotTooLarge
            case HeadlessTerminal.Failure.continuationUnavailable: reason = .continuationUnavailable
            default: reason = worker.writerFailure == nil ? .terminalFailure : .writerFailure
            }
            let failed = PaneCursor(epoch: worker.epoch, pane: worker.identity, generation: generation, sequence: 0)
            if let payload = try? PaneFrame(cursor: failed, kind: .resync(reason)).payload() {
                UnixSocket.sendFrame(fd: fd, payload: payload)
            }
            return
        }
        let writers = DispatchGroup()
        defer {
            shutdown(fd, SHUT_RDWR)
            worker.unsubscribe(stream)
            writers.wait()
        }
        guard let published = try? PaneFrame(cursor: cursor, kind: .published).payload(),
              UnixSocket.sendFrame(fd: fd, payload: published) else { return }
        DispatchQueue.global().async(group: writers) {
            defer { shutdown(fd, SHUT_RDWR) }
            while let payload = stream.nextFrame() {
                guard UnixSocket.sendFrame(fd: fd, payload: payload) else { return }
            }
        }
        do {
            while let payload = UnixSocket.receiveFrame(fd: fd, maxSize: PaneFrame.maxSize) {
                try worker.receive(PaneFrame(payload: payload), from: stream, attachment: attachment)
            }
        } catch { return }
    }
}
