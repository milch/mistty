import Darwin
import Foundation
import MisttyShared
import os

@MainActor
final class DaemonClient {
    private var connection: Connection?
    private(set) var cursor: PaneCursor?
    private var subscribed = false
    private var attempt: UUID?

    func attach(paths: DaemonPaths) async throws -> Welcome {
        guard connection == nil, attempt == nil else { throw RemoteSurface.Failure.invalidStream }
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

    func send(_ frame: PaneFrame) -> Bool {
        guard subscribed, frame.cursor == cursor, let connection else { return false }
        return connection.enqueue(frame)
    }

    func flushReady() async throws {
        guard let connection else { throw RemoteSurface.Failure.disconnected }
        try await connection.flush()
    }

    func disconnect() {
        attempt = nil
        connection?.disconnect()
        connection = nil
        cursor = nil
        subscribed = false
    }

    isolated deinit { connection?.disconnect() }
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
