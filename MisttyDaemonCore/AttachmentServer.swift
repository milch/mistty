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
        ready()
        Thread.detachNewThread { [self] in acceptClients(commands, serve: cli) }
        acceptClients(gui, serve: negotiate)
    }

    private func acceptClients(_ listener: SocketOwner.Listener, serve: @escaping @Sendable (Int32) -> Void) -> Never {
        let capacity = DispatchSemaphore(value: 32)
        while true {
            let fd = accept(listener.fileDescriptor, nil, nil)
            if fd < 0 {
                if errno != EINTR { usleep(10_000) }
                continue
            }
            var on: Int32 = 1
            guard UnixSocket.isSameUser(fd: fd), fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  capacity.wait(timeout: .now()) == .success else {
                close(fd)
                continue
            }
            guard admission.enter() else {
                close(fd)
                capacity.signal()
                continue
            }
            DispatchQueue.global().async { [admission] in
                defer {
                    close(fd)
                    admission.leave()
                    capacity.signal()
                }
                serve(fd)
            }
        }
    }

    private func negotiate(_ fd: Int32) {
        guard let payload = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 2),
              let hello = try? JSONDecoder().decode(Hello.self, from: payload) else { return }
        let result: Result<Welcome, Handshake.Failure>
        do { result = .success(try handshake.negotiate(hello)) }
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
                        exit(owner.withdrawEndpoints() ? EXIT_SUCCESS : EXIT_FAILURE)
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
