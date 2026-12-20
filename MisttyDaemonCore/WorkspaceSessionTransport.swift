import Darwin
import Foundation
import MisttyShared

package struct WorkspaceSessionTransport: Sendable {
    private typealias Request = (AttachmentFrame<GUIControl>, Int)
    private let channel: AttachmentChannel<DaemonControl, GUIControl>
    private let attachment: UUID
    private let workspace: WorkspaceService
    private let panes: PaneMultiplexer

    package static func serve(_ fd: Int32, welcome: Welcome, workspace: WorkspaceService) {
        guard let attachment = welcome.attachment, welcome.epoch == workspace.epoch else { return }
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return }
        let handle = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
        guard let channel = try? AttachmentChannel<DaemonControl, GUIControl>(socket: handle, compact: welcome.compactFrames == true) else { return }
        let panes = PaneMultiplexer(attachment: attachment, channel: channel, clipboard: workspace.clipboard)
        Self(channel: channel, attachment: attachment, workspace: workspace, panes: panes).run()
    }

    private func run() {
        let budget = ConnectionBudget()
        let (requests, pending) = AsyncStream<Request>.makeStream(bufferingPolicy: .bufferingOldest(512))
        let commands = Task { await process(requests, budget: budget) }
        defer {
            panes.close()
            commands.cancel()
            pending.finish()
            channel.disconnect()
        }

        while let frame = try? channel.read() {
            let cost: Int
            switch frame {
            case .control(.clipboard(let reply)):
                guard reply.key.attachment == attachment else { return }
                _ = workspace.clipboard.reply(reply)
                continue
            case .control(.viewport(let id, let cursor, let text)):
                panes.resolve(id, cursor: cursor, text: text)
                continue
            case .control(.subscribe): cost = 4096
            case .control(.unsubscribe(let pane, let generation)):
                panes.hide(pane, generation: generation)
                cost = 4096
            case .control(.focus): cost = 4096
            case .control: cost = GUIControl.maxSize
            case .pane(let pane): cost = pane.bytes.count + 512
            }
            guard budget.reserve(cost), case .enqueued = pending.yield((frame, cost)) else { return }
        }
    }

    private func process(_ requests: AsyncStream<Request>, budget: ConnectionBudget) async {
        defer {
            workspace.clipboard.cancel(attachment: attachment)
            channel.disconnect()
        }
        var reloadFailed = false
        do { try await workspace.reloadConfig(attachment: attachment, onAttach: true) }
        catch { reloadFailed = true }
        guard var changes = await subscribe() else { return }
        defer { changes.cancel() }
        if reloadFailed, !channel.enqueue(.control(.reloadFailed)) { return }
        await workspace.install(panes)
        workspace.clipboard.attach(attachment) { [channel, panes] event in
            if case .request(let request) = event, panes.subscription(request.key.pane)?.readyCursor == nil { return false }
            return channel.enqueue(.control(.clipboard(event)))
        }
        for await (frame, cost) in requests {
            budget.release(cost)
            guard !Task.isCancelled else { return }
            switch frame {
            case .pane(let pane):
                panes.receive(pane)
            case .control(.subscribe(let pane, let generation)):
                guard panes.register(pane, generation: generation) else { return }
                panes.start(pane, generation: generation, worker: await workspace.worker(pane), epoch: workspace.epoch)
            case .control(.unsubscribe(let pane, let generation)):
                guard panes.remove(pane, generation: generation) else { continue }
                await workspace.hidden(pane, attachment: attachment)
            case .control(.reload):
                do { try await workspace.reloadConfig(attachment: attachment) }
                catch { guard channel.enqueue(.control(.reloadFailed)) else { return } }
            case .control(.command(let command)):
                do {
                    try await workspace.execute(command, attachment: attachment)
                } catch {
                    let reason = error as? WorkspaceError ?? .invalidOperation
                    guard channel.enqueue(.control(.rejected(command.id, reason))) else { return }
                }
            case .control(.resync):
                changes.cancel()
                await changes.value
                guard let fresh = await subscribe() else { return }
                changes = fresh
            case .control(.focus(let pane, let sequence)):
                await workspace.focusVisible(pane, through: sequence, panes: panes)
            case .control(.clipboard), .control(.viewport):
                return
            }
        }
    }

    private func subscribe() async -> Task<Void, Never>? {
        let stream = await workspace.subscribe()
        guard let initial = await stream.first(where: { _ in true }),
              !Task.isCancelled, channel.enqueue(.control(.snapshot(initial))) else { return nil }
        return Task {
            for await change in stream {
                guard !Task.isCancelled else { return }
                guard channel.enqueue(.control(.change(change))) else { break }
            }
            if !Task.isCancelled { channel.disconnect() }
        }
    }
}
