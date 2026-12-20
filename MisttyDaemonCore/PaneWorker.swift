import Foundation
import MisttyShared

public final class PaneWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "misttyd.pane")
    private let notifications = DispatchQueue(label: "misttyd.pane.notifications")
    private let terminal: HeadlessTerminal
    private let job: PTYJob
    private let process: DispatchSourceProcess
    private let onExit: @Sendable (Int32) -> Void
    private var size: GridSize
    private var failedWrite: POSIXError?
    private let onWriterFailure: @Sendable (POSIXError) -> Void
    private var finished = false
    private var latestTitle: String?

    public var writerFailure: POSIXError? { queue.sync { failedWrite } }
    public var title: String? { queue.sync { latestTitle } }

    public var pid: pid_t { job.pid }
    package var masterDescriptor: Int32 { job.master }

    public init(argv: [String], cwd: URL, env: [String: String], size: GridSize,
                onWriterFailure: @escaping @Sendable (POSIXError) -> Void = { _ in },
                onExit: @escaping @Sendable (Int32) -> Void) throws {
        terminal = try HeadlessTerminal(size: size)
        job = try PTYJob.spawn(argv: argv, cwd: cwd, env: env, size: size)
        self.size = size
        self.onWriterFailure = onWriterFailure
        self.onExit = onExit
        process = DispatchSource.makeProcessSource(identifier: job.pid, eventMask: .exit, queue: queue)
        queue.sync {
            job.observe(on: queue, read: { [weak self] in self?.drain() },
                        writable: { [weak self] in self?.flush() })
            process.setEventHandler { [weak self] in self?.finish(terminate: false) }
            process.activate()
            finish(terminate: false)
        }
    }

    deinit { process.cancel() }

    public func foregroundGroup() -> pid_t { queue.sync { job.foregroundGroup() } }
    public func text() throws -> String { try queue.sync { try terminal.text() } }
    public func write(_ data: Data) throws {
        try queue.sync {
            if let failedWrite { throw failedWrite }
            do { try job.write(data) }
            catch {
                if let failure = job.writerFailure { recordFailure(failure) }
                throw error
            }
        }
    }

    private func recordFailure(_ failure: POSIXError) {
        guard failedWrite == nil else { return }
        failedWrite = failure
        notifications.async { [onWriterFailure] in onWriterFailure(failure) }
    }

    private func flush() {
        do { try job.flush() }
        catch { recordFailure(error as? POSIXError ?? POSIXError(.EIO)) }
    }

    private func sendReplies() {
        for reply in terminal.drainReplies() {
            guard failedWrite == nil else { return }
            do { try job.write(reply) }
            catch { recordFailure(error as? POSIXError ?? POSIXError(.EIO)) }
        }
    }

    public func resize(_ size: GridSize) throws {
        try queue.sync {
            guard !finished else { throw POSIXError(.EBADF) }
            try terminal.resize(size)
            do {
                try job.resize(size)
            } catch {
                defer { _ = terminal.drainReplies() }
                try terminal.resize(self.size)
                throw error
            }
            self.size = size
            sendReplies()
        }
    }

    public func close() { queue.sync { finish(terminate: true) } }

    private func drain() {
        for _ in 0..<64 {
            guard let data = job.read() else { break }
            terminal.feed(data)
            sendReplies()
            if let latest = terminal.drainTitles().last { latestTitle = latest }
        }
    }

    private func finish(terminate: Bool) {
        guard !finished, let status = job.reap(terminate: terminate) else { return }
        finished = true
        process.cancel()
        drain()
        if job.hasPendingInput { recordFailure(POSIXError(.EPIPE)) }
        job.releaseMaster { [notifications, onExit] in
            notifications.async { onExit(status) }
        }
    }
}
