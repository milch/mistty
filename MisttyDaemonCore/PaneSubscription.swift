import Foundation
import MisttyShared
import os

public final class ConnectionBudget: Sendable {
    private let remaining: OSAllocatedUnfairLock<Int>

    public init(limit: Int = 16 * 1024 * 1024) {
        remaining = OSAllocatedUnfairLock(initialState: limit)
    }

    func reserve(_ count: Int) -> Bool {
        remaining.withLock {
            guard $0 >= count else { return false }
            $0 -= count
            return true
        }
    }

    func release(_ count: Int) { remaining.withLock { $0 += count } }
}

public final class PaneSubscription: @unchecked Sendable {
    let activity = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let condition = NSCondition()
    private let budget: ConnectionBudget
    private let compact: Bool
    private let limit: Int
    private let snapshotLimit: Int
    private let token = UUID()
    private var snapshot: Data?
    private var offset = 0
    private var header: PaneFrame?
    private var live: [PaneFrame?] = []
    private var head = 0
    private var queued = 0
    private static let bulkMinimum = 1024
    private static let flushBytes = 64 * 1024
    private var nextBulkDelivery: DispatchTime?
    private var wakeScheduled = false
    private var control: PaneFrame?
    private var closed = false
    private var ready = false
    private var hidden = false
    private var onInvalidation: (@Sendable (PaneSubscription) async -> Void)?
    private var cursor: PaneCursor?

    public init(budget: ConnectionBudget = ConnectionBudget(), limit: Int = 10 * 1024 * 1024,
                snapshotLimit: Int = PaneFrame.maxSnapshot, compact: Bool = false) {
        self.compact = compact
        self.budget = budget
        self.limit = limit
        self.snapshotLimit = min(snapshotLimit, PaneFrame.maxSnapshot)
    }

    deinit { budget.release(queued) }

    func start(_ cut: SnapshotCut) throws {
        guard cut.bytes.count <= snapshotLimit else { throw HeadlessTerminal.Failure.snapshotTooLarge }
        condition.lock()
        defer { condition.unlock() }
        guard cursor == nil, !closed else { throw POSIXError(.EINVAL) }
        cursor = cut.cursor
        header = PaneFrame(cursor: cut.cursor, kind: .snapshotHeader(
            size: cut.size, configRevision: cut.configRevision, byteCount: cut.bytes.count))
        snapshot = cut.bytes
        condition.signal()
        activity.continuation.yield()
    }

    func enqueue(sequence: UInt64, event: PaneEvent) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, let cursor else { return }
        let next = cursor.at(sequence)
        let frame: PaneFrame
        switch event {
        case .output(let bytes):
            if compact, head < live.count, bytes.count <= limit - queued, budget.reserve(bytes.count) {
                if live[live.count - 1]?.appendOutput(bytes, sequence: sequence) == true {
                    queued += bytes.count
                    if wakeScheduled, let count = live[live.count - 1]?.bytes.count,
                       count >= Self.flushBytes, count - bytes.count < Self.flushBytes {
                        activity.continuation.yield()
                    }
                    return
                }
                budget.release(bytes.count)
            }
            frame = PaneFrame(cursor: next, kind: .output, bytes: bytes)
        case .geometry(let grid): frame = PaneFrame(cursor: next, kind: .geometry(grid))
        case .policy(let revision): frame = PaneFrame(cursor: next, kind: .policy(revision: revision))
        }
        let cost = frame.bytes.count + 512
        guard frame.bytes.count <= PaneFrame.maxChunk, cost <= limit - queued, budget.reserve(cost) else {
            invalidate(.overflow)
            return
        }
        queued += cost
        live.append(frame)
        condition.signal()
        activity.continuation.yield()
    }

    func accepts(_ frame: PaneFrame, attachment: UUID) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, let cursor, frame.cursor == cursor else { return false }
        switch frame.kind {
        case .ready(let id, let ack) where id == attachment && ack == token && snapshot == nil:
            ready = true
            return true
        case .input(let id), .paste(let id), .resize(let id, _):
            return ready && id == attachment
        default:
            return false
        }
    }

    func stop(_ reason: PaneFrame.Reason? = nil) {
        condition.lock()
        defer { condition.unlock() }
        invalidate(reason)
    }

    private func invalidate(_ reason: PaneFrame.Reason?) {
        if !closed, let reason, let cursor { control = PaneFrame(cursor: cursor, kind: .resync(reason)) }
        closed = true
        if let onInvalidation { Task { await onInvalidation(self) } }
        onInvalidation = nil
        header = nil
        snapshot = nil
        live = []
        budget.release(queued)
        queued = 0
        condition.broadcast()
        activity.continuation.yield()
        activity.continuation.finish()
    }

    func watchFocus(_ invalidated: @escaping @Sendable (PaneSubscription) async -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard ready && !closed && !hidden else { return false }
        onInvalidation = invalidated
        return true
    }

    var readyCursor: PaneCursor? {
        condition.lock()
        defer { condition.unlock() }
        return ready && !closed && !hidden ? cursor : nil
    }

    func hide() {
        condition.lock()
        hidden = true
        condition.unlock()
    }

    public func nextFrame(blocking: Bool = true) -> Data? {
        try? next(blocking: blocking)?.payload()
    }

    private func wakeAtDeadline(_ deadline: DispatchTime) {
        guard !wakeScheduled else { return }
        wakeScheduled = true
        DispatchQueue.global().asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            condition.lock()
            defer { condition.unlock() }
            wakeScheduled = false
            if !closed && !live.isEmpty { activity.continuation.yield() }
        }
    }

    package func next(blocking: Bool, now: DispatchTime = .now()) -> PaneFrame? {
        condition.lock()
        defer { condition.unlock() }
        while !closed && snapshot == nil && live.isEmpty {
            guard blocking else { return nil }
            condition.wait()
        }
        if let control {
            self.control = nil
            return control
        }
        guard !closed, let cursor else { return nil }
        if let header {
            self.header = nil
            return header
        }
        if let snapshot {
            if offset < snapshot.count {
                let end = min(snapshot.count, offset + PaneFrame.maxChunk)
                defer { offset = end }
                return PaneFrame(cursor: cursor, kind: .snapshotChunk(offset: offset),
                                 bytes: snapshot.subdata(in: offset..<end))
            }
            self.snapshot = nil
            return PaneFrame(cursor: cursor, kind: .snapshotEnd(token: token))
        }
        guard let frame = live[head] else { return nil }
        if compact, frame.bytes.count >= Self.bulkMinimum {
            if !blocking, live.count == head + 1, frame.bytes.count < Self.flushBytes,
               let deadline = nextBulkDelivery, now < deadline {
                wakeAtDeadline(deadline)
                return nil
            }
            nextBulkDelivery = now + .milliseconds(3)
        } else {
            nextBulkDelivery = nil
        }
        live[head] = nil
        head += 1
        queued -= frame.bytes.count + 512
        budget.release(frame.bytes.count + 512)
        if head * 2 >= live.count {
            live.removeFirst(head)
            head = 0
        }
        return frame
    }
}
