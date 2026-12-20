import Foundation
import MisttyShared
import os

final class PaneMultiplexer: Sendable {
    typealias Channel = AttachmentChannel<DaemonControl, GUIControl>

    private struct Route {
        let generation: UUID
        let stream: PaneSubscription
        var worker: PaneWorker?
    }

    private struct Viewport {
        let cursor: PaneCursor
        let reply: CheckedContinuation<String?, Never>
    }

    private struct State {
        var routes: [PaneIdentity: Route] = [:]
        var viewports: [UUID: Viewport] = [:]
        var transferring: PaneSubscription?
        var waiting: [PaneIdentity: CheckedContinuation<Void, Never>] = [:]
        var pumps = 0
        var closed = false
    }

    let attachment: UUID
    private let channel: Channel
    private let clipboard: ClipboardBroker
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let outgoing = ConnectionBudget()
    private let incoming = ConnectionBudget()

    init(attachment: UUID, channel: Channel, clipboard: ClipboardBroker) {
        self.attachment = attachment
        self.channel = channel
        self.clipboard = clipboard
    }

    func register(_ pane: PaneIdentity, generation: UUID) -> Bool {
        state.withLock {
            guard !$0.closed, $0.routes.count < 256, $0.routes[pane] == nil else { return false }
            $0.routes[pane] = Route(generation: generation, stream: PaneSubscription(budget: outgoing, compact: channel.compact))
            return true
        }
    }

    func start(_ pane: PaneIdentity, generation: UUID, worker: PaneWorker?, epoch: UUID) {
        guard let route = state.withLock({ state -> Route? in
            guard !state.closed, state.routes[pane]?.generation == generation else { return nil }
            guard state.pumps < 512 else { channel.disconnect(); return nil }
            state.routes[pane]?.worker = worker
            state.pumps += 1
            return state.routes[pane]
        }) else { return }
        Task {
            defer {
                release(route.stream)
                state.withLock {
                    if $0.routes[pane]?.stream === route.stream { $0.routes[pane]?.worker = nil }
                    $0.pumps -= 1
                }
            }
            do {
                guard let worker else { throw WorkspaceError.stalePane }
                while state.withLock({ $0.routes[pane]?.stream === route.stream }) {
                    let cut = try await worker.subscribe(generation: generation, to: route.stream,
                                                         attachment: attachment) { [self] in
                        state.withLock {
                            guard $0.routes[pane]?.stream === route.stream, $0.transferring == nil else { return false }
                            $0.transferring = route.stream
                            return true
                        }
                    }
                    guard let cut else {
                        await withCheckedContinuation { continuation in
                            state.withLock {
                                if $0.transferring != nil, $0.routes[pane]?.stream === route.stream {
                                    $0.waiting[pane] = continuation
                                } else {
                                    continuation.resume()
                                }
                            }
                        }
                        continue
                    }
                    await pump(route.stream, cut: cut)
                    return
                }
            } catch {
                guard state.withLock({ $0.routes[pane]?.stream === route.stream }) else { return }
                let reason: PaneFrame.Reason
                switch error {
                case HeadlessTerminal.Failure.snapshotTooLarge: reason = .snapshotTooLarge
                case HeadlessTerminal.Failure.continuationUnavailable: reason = .continuationUnavailable
                case is POSIXError: reason = .writerFailure
                default: reason = .terminalFailure
                }
                let cursor = PaneCursor(epoch: epoch, pane: pane, generation: generation, sequence: 0)
                _ = await write(PaneFrame(cursor: cursor, kind: .resync(reason)))
            }
        }
    }

    private func release(_ stream: PaneSubscription) {
        state.withLock {
            guard $0.transferring === stream else { return }
            $0.transferring = nil
            for waiter in $0.waiting.values { waiter.resume() }
            $0.waiting.removeAll()
        }
    }

    private func pump(_ stream: PaneSubscription, cut: PaneCursor) async {
        guard await write(PaneFrame(cursor: cut, kind: .published)) else { return }
        for await _ in stream.activity.stream {
            while let frame = stream.next(blocking: false) {
                guard await write(frame) else { return }
                if case .snapshotEnd = frame.kind { release(stream) }
            }
        }
    }

    private func write(_ frame: PaneFrame) async -> Bool {
        await withCheckedContinuation { continuation in
            if !channel.enqueue(.pane(frame), completion: { continuation.resume(returning: $0) }) {
                channel.disconnect()
                continuation.resume(returning: false)
            }
        }
    }

    func receive(_ frame: PaneFrame) {
        guard let route = state.withLock({ $0.routes[frame.cursor.pane] }),
              let worker = route.worker, route.stream.accepts(frame, attachment: attachment) else { return }
        if case .ready = frame.kind { return }
        do { try worker.receive(frame, from: route.stream, attachment: attachment, budget: incoming) }
        catch { route.stream.stop(.overflow) }
    }

    func subscription(_ pane: PaneIdentity) -> PaneSubscription? {
        state.withLock { $0.routes[pane]?.stream }
    }

    func hide(_ pane: PaneIdentity, generation: UUID) {
        guard let route = state.withLock({ $0.routes[pane] }), route.generation == generation else { return }
        route.stream.hide()
        clipboard.hide(pane, attachment: attachment)
    }

    func remove(_ pane: PaneIdentity, generation: UUID) -> Bool {
        guard let route = state.withLock({ state -> Route? in
            guard state.routes[pane]?.generation == generation else { return nil }
            for (id, pending) in state.viewports where pending.cursor.pane == pane {
                state.viewports.removeValue(forKey: id)?.reply.resume(returning: nil)
            }
            state.waiting.removeValue(forKey: pane)?.resume()
            return state.routes.removeValue(forKey: pane)
        }) else { return false }
        if let worker = route.worker { worker.unsubscribe(route.stream, drainInput: true) }
        else { route.stream.stop() }
        clipboard.hide(pane, attachment: attachment)
        return true
    }

    func close() {
        let routes = state.withLock {
            $0.closed = true
            return $0.routes
        }
        for (pane, route) in routes {
            route.stream.stop()
            _ = remove(pane, generation: route.generation)
        }
    }

    func viewport(_ pane: PaneIdentity) async -> String? {
        let id = UUID()
        return await withCheckedContinuation { reply in
            guard let cursor = state.withLock({ state -> PaneCursor? in
                guard !state.closed, state.viewports.count < 16,
                      let cursor = state.routes[pane]?.stream.readyCursor else { return nil }
                state.viewports[id] = Viewport(cursor: cursor, reply: reply)
                return cursor
            }) else { reply.resume(returning: nil); return }
            guard channel.enqueue(.control(.viewport(id, cursor))) else {
                resolve(id, cursor: cursor, text: nil)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                self?.resolve(id, cursor: cursor, text: nil)
            }
        }
    }

    func resolve(_ id: UUID, cursor: PaneCursor, text: String?) {
        state.withLock {
            guard let request = $0.viewports[id], request.cursor == cursor else { return }
            $0.viewports[id] = nil
            let current = $0.routes[cursor.pane]?.stream.readyCursor == cursor
            request.reply.resume(returning: current && (text?.utf8.count ?? 0) <= PaneFrame.maxChunk ? text : nil)
        }
    }

    func notifyStopped() async {
        guard channel.enqueue(.control(.stopped)) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { [channel] in
            channel.disconnect()
        }
        _ = await channel.flush()
    }

    func didReload(_ revision: UInt64) {
        if !channel.enqueue(.control(.reloaded(revision))) { channel.disconnect() }
    }
}
