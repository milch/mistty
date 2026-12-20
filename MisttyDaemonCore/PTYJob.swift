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

    private var suspended: Bool
    private var writerPaused: Bool { suspended || pending.isEmpty }
    private var closingGroups: Set<pid_t> = []
    private var exitStatus: Int32?

    private init(pid: pid_t, master: Int32, suspended: Bool) {
        self.suspended = suspended
        self.pid = pid
        self.master = master
    }

    public static func spawn(argv: [String], cwd: URL, env: [String: String], size: GridSize,
                             suspended: Bool = false) throws -> PTYJob {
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
        let pid = mistty_spawn(&fd, args, cwd.path, vars, size.window, suspended ? 1 : 0)
        guard pid > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return PTYJob(pid: pid, master: fd, suspended: suspended)
    }

    func resume() {
        guard suspended, !closed else { return }
        suspended = false
        if kill(pid, SIGCONT) != 0 { kill(pid, SIGKILL) }
        if !pending.isEmpty { writer?.resume() }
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
        if writerPaused { writer.suspend() }
    }

    func read() -> Data? {
        guard !closed else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16384) { buffer in
            while true {
                let n = Darwin.read(master, buffer.baseAddress, buffer.count)
                if n > 0 { return Data(buffer.prefix(n)) }
                if n < 0, errno == EINTR { continue }
                if n == 0 || errno != EAGAIN { reader?.cancel() }
                return nil
            }
        }
    }

    public func write(_ data: Data) throws {
        if let writerFailure { throw writerFailure }
        guard !closed else { throw POSIXError(.EBADF) }
        guard !data.isEmpty else { return }
        guard data.count <= 4 * 1024 * 1024 - pending.count else { throw POSIXError(.ENOBUFS) }
        let paused = writerPaused
        pending.append(data)
        if paused && !writerPaused { writer?.resume() }
        try flush()
    }

    func flush() throws {
        guard !closed, !writerPaused else { return }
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

    func beginHangup() -> Bool {
        guard !suspended, !closed else { return false }
        closingGroups = [pid]
        let foreground = foregroundGroup()
        if foreground > 1 { closingGroups.insert(foreground) }
        writer?.cancel()
        if foreground > 1, foreground != pid { kill(-foreground, SIGHUP) }
        kill(-pid, SIGHUP)
        for group in closingGroups { kill(-group, SIGCONT) }
        return true
    }

    func escalate() {
        guard !closed else { return }
        for group in closingGroups {
            let members = ForegroundProcessResolver.pidsInPgroup(group)
            if members.contains(where: { getsid($0) == pid }) { kill(-group, SIGKILL) }
        }
        closingGroups.removeAll()
        if exitStatus == nil { kill(pid, SIGKILL) }
    }

    func reap(terminate: Bool) -> Int32? {
        guard !closed else { return nil }
        if terminate { escalate() }
        if exitStatus == nil {
            var status: Int32 = -1
            guard mistty_wait(pid, &status, 0) != 0 else { return terminate ? -1 : nil }
            exitStatus = status
        }
        if closingGroups.contains(where: { kill(-$0, 0) == 0 }) { return nil }
        return exitStatus
    }

    private static func awaitExit(of pid: pid_t, completion: @escaping @Sendable (Int32) -> Void) {
        let queue = DispatchQueue(label: "misttyd.reap")
        queue.async {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            func check() {
                guard !source.isCancelled else { return }
                var status: Int32 = -1
                guard mistty_wait(pid, &status, 0) != 0 else { return }
                source.cancel()
                completion(status)
            }
            source.setEventHandler(handler: check)
            source.activate()
            check()
        }
    }

    func releaseMaster(status: Int32, completion: @escaping @Sendable (Int32) -> Void = { _ in }) {
        released.withLock { $0 = true }
        reader?.cancel()
        if writerPaused { writer?.resume() }
        writer?.cancel()
        if !pending.isEmpty { writerFailure = POSIXError(.EPIPE) }
        pending.removeAll()
        let release: @Sendable () -> Void = { [master, pid] in
            Darwin.close(master)
            if status == -1 {
                Self.awaitExit(of: pid, completion: completion)
            } else {
                completion(status)
            }
        }
        if reader == nil { release() }
        else { sources.notify(queue: .global(), execute: release) }
    }

    public func close() {
        _ = beginHangup()
        if let status = reap(terminate: true) { releaseMaster(status: status) }
    }
}
