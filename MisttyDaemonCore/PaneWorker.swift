import os
import Foundation
import MisttyShared

struct ScopedEffect: Sendable {
    let attachment: UUID?
    let effect: TerminalEffect
}

public final class PaneWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "misttyd.pane")
    private let notifications = DispatchQueue(label: "misttyd.pane.notifications")
    private let handshake: Handshake?
    private let clipboard: ClipboardBroker?
    private let incoming = OSAllocatedUnfairLock(initialState: 4 * 1024 * 1024)
    private var outputAttachment: UUID?
    private var focusAttachment: UUID?
    private let effects = OSAllocatedUnfairLock(initialState: [ScopedEffect]())
    private let onEffects: @Sendable () -> Void
    private let terminal: HeadlessTerminal
    private let job: PTYJob
    private let process: DispatchSourceProcess
    private let onExit: @Sendable (Int32) -> Void
    private var size: GridSize
    private var failedWrite: POSIXError?
    private let onWriterFailure: @Sendable (POSIXError) -> Void
    private var finished = false
    private var closed = false
    private var closing: DispatchGroup?
    private var onDismiss: (@Sendable () -> Void)?
    private var latestTitle: String?
    public let epoch: UUID
    public let identity: PaneIdentity
    private var sequence: UInt64 = 0
    private var configRevision: UInt64 = 0
    private var subscription: PaneSubscription?

    public var writerFailure: POSIXError? { queue.sync { failedWrite } }
    public var title: String? { queue.sync { latestTitle } }

    public var pid: pid_t { job.pid }
    package var masterDescriptor: Int32 { job.master }

    public init(argv: [String], cwd: URL, env: [String: String], size: GridSize,
                epoch: UUID = UUID(), identity: PaneIdentity = PaneIdentity(id: 1, instance: UUID()),
                handshake: Handshake? = nil, clipboard: ClipboardBroker? = nil,
                initialBytes: Data = Data(), suspended: Bool = false, configRevision: UInt64 = 0,
                policy: TerminalPolicy? = nil,
                onEffects: @escaping @Sendable () -> Void = {},
                onDismiss: (@Sendable () -> Void)? = nil,
                onWriterFailure: @escaping @Sendable (POSIXError) -> Void = { _ in },
                onExit: @escaping @Sendable (Int32) -> Void) throws {
        self.handshake = handshake
        self.clipboard = clipboard
        self.configRevision = configRevision
        self.onEffects = onEffects
        self.epoch = epoch
        self.identity = identity
        terminal = try HeadlessTerminal(size: size)
        if let policy { try terminal.configure(policy) }
        job = try PTYJob.spawn(argv: argv, cwd: cwd, env: env, size: size, suspended: suspended)
        self.size = size
        self.onDismiss = onDismiss
        self.onWriterFailure = onWriterFailure
        self.onExit = onExit
        process = DispatchSource.makeProcessSource(identifier: job.pid, eventMask: .exit, queue: queue)
        terminal.clipboard = { [weak self] operation, granted in
            guard let self, let clipboard = self.clipboard else { return .deny }
            return clipboard.handle(operation, pane: self.identity, attachment: self.outputAttachment,
                                    granted: granted, stream: self.subscription) { ClipboardProcess(group: self.foregroundGroup()) }
        }
        try queue.sync {
            job.observe(on: queue, read: { [weak self] in self?.drain() },
                        writable: { [weak self] in self?.flush() })
            process.setEventHandler { [weak self] in self?.finish(terminate: false) }
            process.activate()
            if !initialBytes.isEmpty {
                do { try writeInput(initialBytes) }
                catch { finish(terminate: true); throw error }
            }
            finish(terminate: false)
        }
    }

    func resume() {
        queue.sync { job.resume() }
    }

    deinit { process.cancel() }

    public func foregroundGroup() -> pid_t { job.foregroundGroup() }

    func gridText() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try terminal.gridText(size: size) })
            }
        }
    }

    package func enqueueInput(_ bytes: Data) async throws {
        let deadline = ContinuousClock.now + .seconds(9)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                    try writeInput(bytes)
                })
            }
        }
    }

    func reload(_ revision: UInt64, policy: TerminalPolicy) {
        queue.async { [self] in
            do {
                let needsSnapshot = configRevision != revision
                try terminal.configure(policy, updateDisplay: needsSnapshot)
                if needsSnapshot { try applyEvent(.policy(revision: revision)) }
            } catch { subscription?.stop(.terminalFailure) }
        }
    }

    package func focus(_ focused: Bool, attachment: UUID, stream: PaneSubscription? = nil) {
        queue.async { [self] in
            if focused {
                guard handshake?.currentAttachment == attachment else { return }
                if let stream, stream !== subscription || stream.readyCursor == nil { return }
                focusAttachment = attachment
            } else {
                guard focusAttachment == attachment else { return }
                focusAttachment = nil
            }
            terminal.focus(focused)
            sendReplies()
        }
    }

    public func text() throws -> String { try queue.sync { try terminal.text() } }
    public func write(_ data: Data) throws {
        try queue.sync { try writeInput(data) }
    }

    func startRestoredCommand(_ bytes: Data) {
        queue.async { [self] in
            guard !finished else { return }
            do { try writeInput(bytes) }
            catch { finish(terminate: true) }
        }
    }

    private func writeInput(_ data: Data) throws {
        guard !closed else { throw POSIXError(.EPIPE) }
        if finished, let dismiss = onDismiss, !data.isEmpty {
            onDismiss = nil
            notifications.async(execute: dismiss)
            return
        }
        if let failedWrite { throw failedWrite }
        do { try job.write(data) }
        catch {
            if let failure = job.writerFailure { recordFailure(failure) }
            throw error
        }
    }

    private func recordFailure(_ failure: POSIXError) {
        guard failedWrite == nil else { return }
        failedWrite = failure
        subscription?.stop(.writerFailure)
        notifications.async { [onWriterFailure] in onWriterFailure(failure) }
    }

    private func flush() {
        guard !closed else { return }
        do { try job.flush() }
        catch { recordFailure(error as? POSIXError ?? POSIXError(.EIO)) }
    }

    private func sendReplies() {
        for reply in terminal.drainReplies() {
            guard !finished, failedWrite == nil else { return }
            do { try job.write(reply) }
            catch { recordFailure(error as? POSIXError ?? POSIXError(.EIO)) }
        }
    }

    private func snapshot(generation: UUID) throws -> SnapshotCut {
        if let failedWrite { throw failedWrite }
        let cursor = PaneCursor(epoch: epoch, pane: identity, generation: generation, sequence: sequence)
        return try SnapshotCut(cursor: cursor, size: size, configRevision: configRevision,
                               bytes: terminal.snapshot())
    }

    package func snapshot() throws -> SnapshotCut { try queue.sync { try snapshot(generation: UUID()) } }

    #if MISTTY_PROFILE
    private var measurements: [[String: Int]] = []
    #endif

    private func install(generation: UUID, stream: PaneSubscription) throws -> SnapshotCut {
        #if MISTTY_PROFILE
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        let cut = try snapshot(generation: generation)
        try stream.start(cut)
        subscription?.stop()
        subscription = stream
        #if MISTTY_PROFILE
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        measurements.append(["pause_ns": Int(elapsed), "snapshot_bytes": cut.bytes.count,
                             "grid_rows": Int(size.rows), "history_rows": try terminal.historyRows()])
        #endif
        return cut
    }

    public func subscribe(generation: UUID, to stream: PaneSubscription) throws -> SnapshotCut {
        try queue.sync { try install(generation: generation, stream: stream) }
    }

    func subscribe(generation: UUID, to stream: PaneSubscription, attachment: UUID,
                   acquire: @escaping @Sendable () -> Bool) async throws -> PaneCursor? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard handshake?.currentAttachment == attachment, !closed else { throw CancellationError() }
                    guard acquire() else { return nil }
                    return try install(generation: generation, stream: stream).cursor
                })
            }
        }
    }

    public func unsubscribe(_ stream: PaneSubscription, drainInput: Bool = false) {
        if drainInput { stream.hide() } else { stream.stop() }
        queue.async { [self] in
            if drainInput { stream.stop() }
            if subscription === stream { subscription = nil }
        }
    }

    package func receive(_ frame: PaneFrame, from stream: PaneSubscription, attachment: UUID,
                         budget: ConnectionBudget? = nil) throws {
        let cost = frame.bytes.count + 512
        guard budget?.reserve(cost) != false else { throw POSIXError(.ENOBUFS) }
        guard incoming.withLock({ budget in
            guard cost <= budget else { return false }
            budget -= cost
            return true
        }) else {
            budget?.release(cost)
            throw POSIXError(.ENOBUFS)
        }
        queue.async { [self] in
            defer {
                budget?.release(cost)
                incoming.withLock { $0 += cost }
            }
            guard handshake == nil || handshake?.currentAttachment == attachment,
                  subscription === stream, stream.accepts(frame, attachment: attachment) else { return }
            do {
                switch frame.kind {
                case .input: try writeInput(frame.bytes)
                case .paste: try paste(frame.bytes, attachment: attachment, stream: stream)
                case .resize(_, let grid): try applyEvent(.geometry(grid))
                default: break
                }
            } catch { stream.stop(.writerFailure) }
        }
    }

    private func paste(_ bytes: Data, attachment: UUID, stream: PaneSubscription) throws {
        clipboard?.forgetPaste(identity)
        let process = ClipboardProcess(group: foregroundGroup())
        let granted = try terminal.paste(bytes)
        sendReplies()
        if granted, failedWrite == nil, let process {
            clipboard?.rememberPaste(bytes, pane: identity, attachment: attachment, process: process, stream: stream)
        }
    }

    public func resize(_ size: GridSize) throws { try apply(.geometry(size)) }

    public func apply(_ event: PaneEvent) throws {
        try queue.sync { try applyEvent(event) }
    }

    func takeEffects() -> [ScopedEffect] {
        effects.withLock { pending in
            defer { pending.removeAll() }
            return pending
        }
    }

    private func publish(_ batch: [TerminalEffect], attachment: UUID?) {
        guard !batch.isEmpty else { return }
        let notify = effects.withLock { pending in
            let notify = pending.isEmpty
            for effect in batch {
                if case .title(let title) = effect { latestTitle = title }
                if effect.kind != .notification,
                   let previous = pending.lastIndex(where: {
                       $0.effect.kind == effect.kind || (effect.kind == .title && $0.effect.kind == .notification)
                   }), pending[previous].effect.kind == effect.kind {
                    pending.remove(at: previous)
                }
                if pending.count >= 64 {
                    var seen = Set<TerminalEffect.Kind>()
                    pending = pending.reversed().filter { seen.insert($0.effect.kind).inserted }.reversed()
                }
                pending.append(ScopedEffect(attachment: attachment, effect: effect))
            }
            return notify
        }
        if notify {
            let urgent = batch.contains { $0.kind == .notification || $0.kind == .bell }
            notifications.asyncAfter(deadline: .now() + .milliseconds(urgent ? 0 : 8), execute: onEffects)
        }
    }

    private func applyEvent(_ event: PaneEvent) throws {
        switch event {
        case .output(let data):
            guard !data.isEmpty else { return }
            let attachment = handshake?.currentAttachment
            outputAttachment = attachment
            terminal.feed(data)
            outputAttachment = nil
            publish(terminal.drainEffects(), attachment: attachment)
        case .geometry(let grid):
            guard !finished || onDismiss != nil else { throw POSIXError(.EBADF) }
            guard grid.columns > 0, grid.rows > 0,
                  Int(grid.columns) * Int(grid.rows) <= 1_048_576,
                  grid.pixelWidth <= UInt16.max, grid.pixelHeight <= UInt16.max
            else { throw HeadlessTerminal.Failure.invalidConfiguration }
            guard grid != size else { return }
            try terminal.resize(grid)
            do {
                if !finished { try job.resize(grid) }
            } catch {
                defer { _ = terminal.drainReplies() }
                try terminal.resize(size)
                throw error
            }
            size = grid
            publish([.geometry(grid)], attachment: handshake?.currentAttachment)
        case .policy(let revision):
            configRevision = revision
        }
        sequence += 1
        subscription?.enqueue(sequence: sequence, event: event)
        sendReplies()
    }

    public func close() {
        let group = DispatchGroup()
        close(in: group)
        group.wait()
    }

    func close(in group: DispatchGroup) {
        clipboard?.bind(identity, session: nil)
        group.enter()
        queue.async { [self] in
            guard !closed else { group.leave(); return }
            closed = true
            if job.hasPendingInput { recordFailure(POSIXError(.EPIPE)) }
            onDismiss = nil
            subscription?.stop()
            subscription = nil
            #if MISTTY_PROFILE
            var usage = rusage()
            if let root = DaemonMode.fixtureRoot, getrusage(RUSAGE_SELF, &usage) == 0 {
                let report: [String: Any] = ["cuts": measurements, "max_rss": usage.ru_maxrss]
                let path = URL(filePath: root).appendingPathComponent("pane-\(identity.id).json")
                try? JSONSerialization.data(withJSONObject: report).write(to: path)
            }
            #endif
            guard !finished else { group.leave(); return }
            closing = group
            if job.beginHangup() {
                queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [self] in
                    if !finished { forceClose() }
                }
            } else {
                forceClose()
            }
        }
    }

    private func forceClose() {
        job.escalate()
        finish(terminate: false)
        if !finished {
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in finish(terminate: true) }
        }
    }

    private func drain() {
        var reads = 64
        while reads > 0, var batch = job.read() {
            reads -= 1
            if closed { continue }
            while reads > 0, batch.count < 64 * 1024, let bytes = job.read() {
                reads -= 1
                batch.append(bytes)
            }
            try? applyEvent(.output(batch))
        }
    }

    private func finish(terminate: Bool) {
        guard !finished, let status = job.reap(terminate: terminate) else { return }
        finished = true
        defer {
            closing?.leave()
            closing = nil
        }
        clipboard?.bind(identity, session: nil)
        process.cancel()
        drain()
        if !terminate, onDismiss != nil {
            try? applyEvent(.output(Data("\r\nPress any key to close.\r\n".utf8)))
        }
        if job.hasPendingInput { recordFailure(POSIXError(.EPIPE)) }
        job.releaseMaster(status: status) { [notifications, onExit] status in
            notifications.async { onExit(status) }
        }
    }
}
