import Foundation
import MisttyShared

public final class PaneWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "misttyd.pane")
    private let terminal: HeadlessTerminal
    private let job: PTYJob
    private let process: DispatchSourceProcess
    private let onExit: @Sendable (Int32) -> Void
    private var finished = false
    private var latestTitle: String?

    public var title: String? { queue.sync { latestTitle } }

    public var pid: pid_t { job.pid }
    package var masterDescriptor: Int32 { job.master }

    public init(argv: [String], cwd: URL, env: [String: String], size: GridSize,
                onExit: @escaping @Sendable (Int32) -> Void) throws {
        terminal = try HeadlessTerminal(size: size)
        job = try PTYJob.spawn(argv: argv, cwd: cwd, env: env, size: size)
        self.onExit = onExit
        process = DispatchSource.makeProcessSource(identifier: job.pid, eventMask: .exit, queue: queue)
        queue.sync {
            job.observe(on: queue, read: { [weak self] in self?.drain() },
                        writable: { [weak self] in try? self?.job.flush() })
            process.setEventHandler { [weak self] in self?.finish(terminate: false) }
            process.activate()
            finish(terminate: false)
        }
    }

    deinit { process.cancel() }

    public func foregroundGroup() -> pid_t { queue.sync { job.foregroundGroup() } }
    public func text() throws -> String { try queue.sync { try terminal.text() } }
    public func write(_ data: Data) throws { try queue.sync { try job.write(data) } }

    public func resize(_ size: GridSize) throws {
        try queue.sync {
            try job.resize(size)
            try terminal.resize(size)
        }
    }

    public func close() { queue.sync { finish(terminate: true) } }

    private func drain() {
        for _ in 0..<64 {
            guard let data = job.read() else { break }
            terminal.feed(data)
            for reply in terminal.drainReplies() { try? job.write(reply) }
            if let latest = terminal.drainTitles().last { latestTitle = latest }
        }
    }

    private func finish(terminate: Bool) {
        guard !finished, let status = job.reap(terminate: terminate) else { return }
        finished = true
        process.cancel()
        drain()
        job.releaseMaster { [onExit] in onExit(status) }
    }
}
