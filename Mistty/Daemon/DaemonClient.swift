import AppKit
import Darwin
import Foundation
import MisttyShared
import os

@MainActor
final class DaemonClient {
    private typealias Channel = AttachmentChannel<GUIControl, DaemonControl>
    private var channel: Channel?
    private var replica: WorkspaceReplica?
    private var welcome: Welcome?
    private var inboxes: [PaneIdentity: Inbox] = [:]
    private var buffered = 0
    var viewport: ((PaneCursor) -> String?)?
    var onReload: ((UInt64?) -> Void)?

    @MainActor
    private final class Inbox {
        let generation = UUID()
        var cursor: PaneCursor?
        var frames: [PaneFrame?] = []
        var head = 0
        var cost = 0
        var waiting: CheckedContinuation<PaneFrame?, Error>?
    }

    private var connection: Connection?
    var clipboard: Clipboard?
    private(set) var cursor: PaneCursor?
    private var subscribed = false
    private var attempt: UUID?

    func attach(welcome: Welcome, connection: FileHandle, replica: WorkspaceReplica) async throws {
        guard channel == nil, self.connection == nil, attempt == nil,
              welcome.attachment != nil, welcome.version == 1, welcome.codec == Handshake.codec,
              !replica.isAttached else {
            throw RemoteSurface.Failure.invalidStream
        }
        let channel = try Channel(socket: connection)
        self.channel = channel
        do {
            let frame = try await Self.next(channel, deadline: .now() + 10)
            try Task.checkCancellation()
            guard self.channel === channel, case .control(.snapshot(let initial)) = frame else {
                throw RemoteSurface.Failure.invalidStream
            }
            self.replica = replica
            self.welcome = welcome
            try replica.attach(initial) { control in
                guard channel.enqueue(.control(control)) else {
                    channel.disconnect()
                    return false
                }
                return true
            }
        } catch {
            if self.channel === channel { disconnect() }
            throw error
        }
        Task { [weak self] in
            do {
                while true {
                    let frame = try await Self.next(channel)
                    guard let self, self.channel === channel else { return }
                    try receive(frame, replica: replica)
                }
            } catch {
                if self?.channel === channel { self?.disconnect() }
            }
        }
    }

    private static func next(_ channel: Channel, deadline: DispatchTime? = nil) async throws -> AttachmentFrame<DaemonControl> {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result { try channel.read(deadline: deadline) })
                }
            }
        } onCancel: {
            channel.disconnect()
        }
    }

    private func receive(_ frame: AttachmentFrame<DaemonControl>, replica: WorkspaceReplica) throws {
        switch frame {
        case .control(.snapshot(let snapshot)): try replica.replace(snapshot)
        case .control(.change(let change)): try replica.apply(change)
        case .control(.rejected(let id, let error)): try replica.reject(id, error: error)
        case .control(.clipboard(let event)):
            if let clipboard { clipboard.receive(event) }
            else if case .request(let request) = event {
                guard channel?.enqueue(.control(.clipboard(ClipboardReply(request, .deny)))) == true else {
                    throw RemoteSurface.Failure.disconnected
                }
            }
        case .control(.reloaded(let revision)): onReload?(revision)
        case .control(.reloadFailed): onReload?(nil)
        case .control(.viewport(let id, let cursor)):
            let current = inboxes[cursor.pane]?.cursor == cursor
            let text = current ? viewport?(cursor) : nil
            let value = (text?.utf8.count ?? 0) <= PaneFrame.maxChunk ? text : nil
            if channel?.enqueue(.control(.viewport(id, cursor, value))) != true, value != nil {
                _ = channel?.enqueue(.control(.viewport(id, cursor, nil)))
            }
        case .pane(let frame):
            let cursor = frame.cursor
            guard let inbox = inboxes[cursor.pane], inbox.generation == cursor.generation,
                  cursor.epoch == welcome?.epoch else { return }
            if case .published = frame.kind { inbox.cursor = cursor }
            if let waiting = inbox.waiting {
                inbox.waiting = nil
                waiting.resume(returning: frame)
                return
            }
            let cost = frame.bytes.count + 512
            guard inbox.cost + cost <= 4 * 1024 * 1024, buffered + cost <= 16 * 1024 * 1024 else {
                unsubscribe(cursor.pane)
                return
            }
            inbox.frames.append(frame)
            inbox.cost += cost
            buffered += cost
        }
    }

    func attach(paths: DaemonPaths) async throws -> Welcome {
        guard channel == nil, connection == nil, attempt == nil else { throw RemoteSurface.Failure.invalidStream }
        let token = UUID()
        attempt = token
        defer { if attempt == token { attempt = nil } }
        let (channel, welcome, published) = try await Connection.open(paths)
        try Task.checkCancellation()
        guard attempt == token else { throw CancellationError() }
        connection = channel
        cursor = published
        return welcome
    }

    func subscribe(_ pane: PaneIdentity) async throws -> AsyncThrowingStream<PaneFrame, Error> {
        if let channel {
            guard inboxes[pane] == nil, let welcome else { throw RemoteSurface.Failure.invalidStream }
            let inbox = Inbox()
            guard channel.enqueue(.control(.subscribe(pane, generation: inbox.generation))) else {
                throw RemoteSurface.Failure.disconnected
            }
            inboxes[pane] = inbox
            return AsyncThrowingStream(unfolding: { [weak self] in
                guard let self else { return nil }
                return try await withTaskCancellationHandler {
                    try await self.next(pane, inbox: inbox, epoch: welcome.epoch)
                } onCancel: {
                    Task { @MainActor in
                        if self.inboxes[pane] === inbox { self.unsubscribe(pane) }
                    }
                }
            })
        }
        guard !subscribed, let connection, cursor?.pane == pane else {
            throw RemoteSurface.Failure.invalidStream
        }
        subscribed = true
        return AsyncThrowingStream(unfolding: {
            try await withTaskCancellationHandler {
                try await connection.next()
            } onCancel: {
                connection.disconnect()
            }
        })
    }

    private func next(_ pane: PaneIdentity, inbox: Inbox, epoch: UUID) async throws -> PaneFrame? {
        try Task.checkCancellation()
        guard inboxes[pane] === inbox, welcome?.epoch == epoch else { throw RemoteSurface.Failure.disconnected }
        guard inbox.waiting == nil else { throw RemoteSurface.Failure.invalidStream }
        if inbox.frames.isEmpty {
            return try await withCheckedThrowingContinuation { inbox.waiting = $0 }
        }
        guard let frame = inbox.frames[inbox.head] else { throw RemoteSurface.Failure.invalidStream }
        inbox.frames[inbox.head] = nil
        inbox.head += 1
        if inbox.head * 2 >= inbox.frames.count {
            inbox.frames.removeFirst(inbox.head)
            inbox.head = 0
        }
        let cost = frame.bytes.count + 512
        inbox.cost -= cost
        buffered -= cost
        return frame
    }

    func unsubscribe(_ pane: PaneIdentity) {
        guard let inbox = inboxes.removeValue(forKey: pane) else { return }
        clipboard?.hide(pane)
        inbox.waiting?.resume(returning: nil)
        inbox.waiting = nil
        buffered -= inbox.cost
        inbox.frames.removeAll()
        if channel?.enqueue(.control(.unsubscribe(pane, generation: inbox.generation))) == false {
            channel?.disconnect()
        }
    }

    private func control(_ request: GUIControl) {
        if channel?.enqueue(.control(request)) == false { channel?.disconnect() }
    }

    func reportFocus(_ pane: PaneIdentity?, through sequence: UInt64) {
        control(.focus(pane, through: sequence))
    }

    func reply(_ decision: ClipboardReply) {
        guard decision.key.attachment == welcome?.attachment else { return }
        control(.clipboard(decision))
    }

    func reloadConfig() { control(.reload) }

    func send(_ frame: PaneFrame) -> Bool {
        if let channel {
            guard inboxes[frame.cursor.pane]?.cursor == frame.cursor else { return false }
            guard channel.enqueue(.pane(frame)) else {
                unsubscribe(frame.cursor.pane)
                return false
            }
            return true
        }
        guard subscribed, frame.cursor == cursor, let connection else { return false }
        return connection.enqueue(frame)
    }

    func flushReady() async throws {
        if let channel {
            guard await channel.flush(), self.channel === channel else { throw RemoteSurface.Failure.disconnected }
            return
        }
        guard let connection else { throw RemoteSurface.Failure.disconnected }
        try await connection.flush()
    }

    func disconnect() {
        attempt = nil
        clipboard?.disconnect()
        clipboard = nil
        connection?.disconnect()
        connection = nil
        cursor = nil
        subscribed = false
        channel?.disconnect()
        channel = nil
        welcome = nil
        for pane in inboxes.keys { unsubscribe(pane) }
        let old = replica
        replica = nil
        old?.disconnect()
    }

    isolated deinit { disconnect() }
}

private final class Connection: Sendable {
    private let socket: FileHandle
    private let reader = DispatchQueue(label: "mistty.gui.read")
    private let writer = DispatchQueue(label: "mistty.gui.write")
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var closed = false
        var restoring = true
        var available = 4 * 1024 * 1024
    }

    private init(fd: Int32) {
        socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func open(_ paths: DaemonPaths) async throws -> (Connection, Welcome, PaneCursor) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    var info = stat()
                    guard lstat(paths.directory, &info) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                          info.st_mode & 0o7777 == 0o700 else { throw POSIXError(.EPERM) }
                    let fd = UnixSocket.connect(path: paths.gui, nonBlocking: true)
                    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let channel = Connection(fd: fd)
                    let hello = try JSONEncoder().encode(Hello(role: .gui))
                    guard UnixSocket.sendFrame(fd: fd, payload: hello),
                          let bytes = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize,
                                                              deadline: .now() + 3) else {
                        throw RemoteSurface.Failure.disconnected
                    }
                    let reply = try JSONDecoder().decode(Handshake.Reply.self, from: bytes)
                    if let error = reply.error { throw error }
                    guard let welcome = reply.welcome, welcome.attachment != nil,
                          welcome.version == 1, welcome.codec == Handshake.codec else {
                        throw Handshake.Failure.incompatible
                    }
                    let frame = try channel.read(deadline: .now() + 10)
                    guard frame.cursor.epoch == welcome.epoch else { throw RemoteSurface.Failure.invalidStream }
                    if case .resync(let reason) = frame.kind { throw RemoteSurface.Failure.resync(reason) }
                    guard frame.kind == .published else { throw RemoteSurface.Failure.invalidStream }
                    return (channel, welcome, frame.cursor)
                })
            }
        }
    }

    private func read(deadline: DispatchTime) throws -> PaneFrame {
        guard let payload = UnixSocket.receiveFrame(fd: socket.fileDescriptor, maxSize: PaneFrame.maxSize,
                                                   deadline: deadline) else {
            throw RemoteSurface.Failure.disconnected
        }
        return try PaneFrame(payload: payload)
    }

    func next() async throws -> PaneFrame {
        try await withCheckedThrowingContinuation { continuation in
            reader.async { [self] in
                do {
                    let restoring = state.withLock { $0.restoring }
                    let frame = try read(deadline: restoring ? .now() + 10 : .distantFuture)
                    guard !state.withLock({ $0.closed }) else { throw RemoteSurface.Failure.disconnected }
                    continuation.resume(returning: frame)
                } catch {
                    disconnect()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func enqueue(_ frame: PaneFrame) -> Bool {
        let cost = frame.bytes.count + 512
        guard state.withLock({ state in
            guard !state.closed, cost <= state.available else { return false }
            state.available -= cost
            return true
        }) else {
            disconnect()
            return false
        }
        writer.async { [self] in
            defer { state.withLock { $0.available += cost } }
            guard !state.withLock({ $0.closed }) else { return }
            do {
                if case .input = frame.kind, frame.bytes.count > PaneFrame.maxChunk {
                    for start in stride(from: 0, to: frame.bytes.count, by: PaneFrame.maxChunk) {
                        let end = min(start + PaneFrame.maxChunk, frame.bytes.count)
                        let chunk = frame.bytes.subdata(in: start..<end)
                        try write(PaneFrame(cursor: frame.cursor, kind: frame.kind, bytes: chunk))
                    }
                } else {
                    try write(frame)
                }
            } catch {
                disconnect()
            }
        }
        return true
    }

    private func write(_ frame: PaneFrame) throws {
        let payload = try frame.payload()
        var length = UInt32(payload.count).bigEndian
        var bytes = Data(bytes: &length, count: 4)
        bytes.append(payload)
        let fd = socket.fileDescriptor
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                guard !state.withLock({ $0.closed }) else { throw RemoteSurface.Failure.disconnected }
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0, errno == EAGAIN {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    guard poll(&pfd, 1, 2000) > 0 else { throw RemoteSurface.Failure.disconnected }
                } else if n == 0 || errno != EINTR {
                    throw RemoteSurface.Failure.disconnected
                }
            }
        }
    }

    func flush() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async { [self] in
                let closed = state.withLock {
                    $0.restoring = false
                    return $0.closed
                }
                if closed {
                    continuation.resume(throwing: RemoteSurface.Failure.disconnected)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func disconnect() {
        let wasClosed = state.withLock {
            let wasClosed = $0.closed
            $0.closed = true
            return wasClosed
        }
        if !wasClosed {
            DispatchQueue.global().async { [socket] in
                shutdown(socket.fileDescriptor, SHUT_RDWR)
            }
        }
    }
}

extension DaemonClient {
    @MainActor
    final class Clipboard {
        typealias Choice = ClipboardPermissionCoordinator.Choice
        typealias Prompt = (ClipboardRequest, @escaping (Choice) -> Void) -> NSWindow?

        private struct Pending {
            let request: ClipboardRequest
            var sheet: NSWindow?
            var choice: Choice?
        }

        private let attachment: UUID
        private let coordinator = ClipboardPermissionCoordinator()
        private var pending: [UUID: Pending] = [:]
        private var connected = true
        private let config: () -> MisttyConfig
        private let visible: (PaneIdentity) -> Bool
        private let read: () -> String?
        private let write: (String) -> Void
        private let prompt: Prompt
        private let reply: (ClipboardReply) -> Void

        init(attachment: UUID, config: @escaping () -> MisttyConfig = { MisttyConfig.current },
             visible: @escaping (PaneIdentity) -> Bool = { _ in true },
             read: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) },
             write: @escaping (String) -> Void = {
                 NSPasteboard.general.clearContents()
                 NSPasteboard.general.setString($0, forType: .string)
             },
             prompt: @escaping Prompt, reply: @escaping (ClipboardReply) -> Void) {
            self.attachment = attachment
            self.config = config
            self.visible = visible
            self.read = read
            self.write = write
            self.prompt = prompt
            self.reply = reply
        }

        convenience init(attachment: UUID, window: @escaping (PaneIdentity) -> NSWindow?,
                         reply: @escaping (ClipboardReply) -> Void) {
            self.init(attachment: attachment, visible: { window($0) != nil }, prompt: { request, complete in
                guard let target = window(request.key.pane), target.attachedSheet == nil else {
                    complete(.denyOnce)
                    return nil
                }
                return ClipboardPermissionCoordinator.shared.presentPrompt(
                    executable: request.key.process.executable, on: target, completion: complete)
            }, reply: reply)
        }

        func receive(_ event: ClipboardEvent) {
            guard connected else { return }
            switch event {
            case .request(let request):
                let key = request.key
                guard key.attachment == attachment, pending[key.id] == nil else { return }
                guard visible(key.pane), pending.count < 32 else { reply(ClipboardReply(request, .deny)); return }
                pending[key.id] = Pending(request: request)
                if case .write(let bytes) = request.operation {
                    answer(request, bytes.count <= ClipboardRequest.maxBytes ? .allowOnce : .denyOnce)
                    return
                }
                switch policy(key) {
                case .allow: answer(request, .allowOnce)
                case .deny: answer(request, .denyOnce)
                case .prompt:
                    let sheet = prompt(request) { [weak self] choice in
                        guard let self else { return }
                        self.answer(request, self.policy(key) == .deny ? .denyOnce : choice)
                    }
                    pending[key.id]?.sheet = sheet
                }
            case .finished(let key, let accepted):
                finish(key, accepted: accepted)
            case .closed(let id, let session):
                guard id == attachment else { return }
                for item in pending.values where item.request.key.session == session {
                    finish(item.request.key, accepted: false)
                }
                coordinator.clearSession(session)
            }
        }

        private func policy(_ key: ClipboardRequest.Key) -> ClipboardReadMode {
            coordinator.decision(forExecutable: key.process.executable, sessionID: key.session, config: config())
        }

        private func answer(_ request: ClipboardRequest, _ choice: Choice) {
            let id = request.key.id
            guard connected, let item = pending[id], item.choice == nil else { return }
            let choice = visible(request.key.pane) ? choice : .denyOnce
            pending[id]?.choice = choice
            let persistence: ClipboardDecision.Persistence
            switch choice {
            case .denyOnce, .denyAlways:
                reply(ClipboardReply(request, .deny, persistDenial: choice == .denyAlways))
                return
            case .allowOnce: persistence = .once
            case .allowAlways: persistence = .always
            case .allowSession: persistence = .session
            }
            var data: Data?
            var available = false
            if case .read(let text, let list) = request.operation {
                if let value = read(), !value.isEmpty {
                    available = list
                    if text, value.utf8.count <= ClipboardRequest.maxBytes { data = Data(value.utf8) }
                }
                if data == nil && !list {
                    pending[id]?.choice = .denyOnce
                    reply(ClipboardReply(request, .deny))
                    return
                }
            }
            reply(ClipboardReply(request, .allow(text: data, available: available, persistence: persistence)))
        }

        private func finish(_ key: ClipboardRequest.Key, accepted: Bool) {
            guard pending[key.id]?.request.key == key, let item = pending.removeValue(forKey: key.id) else { return }
            if let sheet = item.sheet { sheet.sheetParent?.endSheet(sheet) }
            guard accepted, visible(key.pane), let choice = item.choice else { return }
            let result = coordinator.applyChoice(choice, executable: key.process.executable, sessionID: key.session)
            if let rule = result.persist { coordinator.persist(rule) }
            if case .write(let bytes) = item.request.operation, result.allowed {
                write(String(decoding: bytes, as: UTF8.self))
            }
        }

        func hide(_ pane: PaneIdentity) {
            for item in pending.values where item.request.key.pane == pane {
                finish(item.request.key, accepted: false)
                if item.choice == nil { reply(ClipboardReply(item.request, .deny)) }
            }
        }

        func disconnect() {
            connected = false
            for item in pending.values { finish(item.request.key, accepted: false) }
            coordinator.clearOverrides()
        }
    }
}
