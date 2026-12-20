import Foundation
import os
import MisttyPTY
import MisttyShared

private extension GridSize {
    var window: winsize {
        winsize(ws_row: rows, ws_col: columns, ws_xpixel: UInt16(clamping: pixelWidth),
                ws_ypixel: UInt16(clamping: pixelHeight))
    }
}

public final class PTYJob {
    public let pid: pid_t
    let master: Int32
    private let released = OSAllocatedUnfairLock(initialState: false)
    private var closed: Bool { released.withLock { $0 } }
    private var pending = Data()
    var hasPendingInput: Bool { !pending.isEmpty }
    private(set) var writerFailure: POSIXError?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private let sources = DispatchGroup()

    private init(pid: pid_t, master: Int32) {
        self.pid = pid
        self.master = master
    }

    public static func spawn(argv: [String], cwd: URL, env: [String: String], size: GridSize) throws -> PTYJob {
        let environment = env.map { "\($0.key)=\($0.value)" }
        guard let path = argv.first, !path.isEmpty, cwd.isFileURL,
              size.columns > 0, size.rows > 0,
              env.keys.allSatisfy({ !$0.isEmpty && !$0.contains("=") }),
              (argv + environment + [cwd.path]).allSatisfy({ !$0.utf8.contains(0) })
        else { throw POSIXError(.EINVAL) }

        let args = argv.map { strdup($0) } + [nil]
        let vars = environment.map { strdup($0) } + [nil]
        defer { (args + vars).forEach { free($0) } }
        guard !args.dropLast().contains(nil), !vars.dropLast().contains(nil) else {
            throw POSIXError(.ENOMEM)
        }
        var fd: Int32 = -1
        let pid = mistty_spawn(&fd, args, cwd.path, vars, size.window)
        guard pid > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return PTYJob(pid: pid, master: fd)
    }

    deinit { close() }

    public func foregroundGroup() -> pid_t {
        released.withLock { [master] closed in closed ? -1 : tcgetpgrp(master) }
    }

    func observe(on queue: DispatchQueue, read: @escaping @Sendable () -> Void,
                 writable: @escaping @Sendable () -> Void) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
        self.reader = reader
        self.writer = writer
        reader.setEventHandler(handler: read)
        writer.setEventHandler(handler: writable)
        sources.enter()
        sources.enter()
        reader.setCancelHandler { [sources] in sources.leave() }
        writer.setCancelHandler { [sources] in sources.leave() }
        reader.activate()
        writer.activate()
        if pending.isEmpty { writer.suspend() }
    }

    func read() -> Data? {
        guard !closed else { return nil }
        var bytes = Data(count: 16384)
        while true {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
            if n > 0 { return bytes.prefix(n) }
            if n < 0, errno == EINTR { continue }
            if n == 0 || errno != EAGAIN { reader?.cancel() }
            return nil
        }
    }

    public func write(_ data: Data) throws {
        if let writerFailure { throw writerFailure }
        guard !closed else { throw POSIXError(.EBADF) }
        guard !data.isEmpty else { return }
        guard data.count <= 4 * 1024 * 1024 - pending.count else { throw POSIXError(.ENOBUFS) }
        if pending.isEmpty { writer?.resume() }
        pending.append(data)
        try flush()
    }

    func flush() throws {
        guard !closed, !pending.isEmpty else { return }
        defer { if pending.isEmpty { writer?.suspend() } }
        while !pending.isEmpty {
            let n = pending.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
            if n > 0 { pending.removeFirst(n); continue }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN, writer != nil { return }
            let failure = POSIXError(n < 0 ? (.init(rawValue: errno) ?? .EIO) : .EIO)
            writerFailure = failure
            pending.removeAll()
            throw failure
        }
    }

    public func resize(_ size: GridSize) throws {
        guard !closed, size.columns > 0, size.rows > 0 else { throw POSIXError(.EINVAL) }
        guard mistty_resize(master, size.window) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    func reap(terminate: Bool) -> Int32? {
        guard !closed else { return nil }
        if terminate {
            let group = foregroundGroup()
            if group > 0, group != pid { kill(-group, SIGKILL) }
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
        var status: Int32 = -1
        guard mistty_wait(pid, &status, terminate ? 1 : 0) != 0 else { return nil }
        return status
    }

    func releaseMaster(completion: @escaping @Sendable () -> Void = {}) {
        released.withLock { $0 = true }
        reader?.cancel()
        if pending.isEmpty { writer?.resume() }
        writer?.cancel()
        if !pending.isEmpty { writerFailure = POSIXError(.EPIPE) }
        pending.removeAll()
        if reader == nil {
            Darwin.close(master)
            completion()
        } else {
            sources.notify(queue: .global()) { [master] in
                Darwin.close(master)
                completion()
            }
        }
    }

    public func close() {
        if reap(terminate: true) != nil { releaseMaster() }
    }
}
