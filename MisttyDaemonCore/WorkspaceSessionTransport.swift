import Darwin
import Foundation
import MisttyShared

package struct WorkspaceSessionTransport: Sendable {
    private let channel: AttachmentChannel<DaemonControl, GUIControl>
    private let attachment: UUID
    private let workspace: WorkspaceService

    package static func serve(_ fd: Int32, welcome: Welcome, workspace: WorkspaceService) {
        guard let attachment = welcome.attachment, welcome.epoch == workspace.epoch else { return }
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return }
        let handle = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
        guard let channel = try? AttachmentChannel<DaemonControl, GUIControl>(socket: handle) else { return }
        Self(channel: channel, attachment: attachment, workspace: workspace).run()
    }

    private func run() {
        let (requests, pending) = AsyncStream<GUIControl>.makeStream(bufferingPolicy: .bufferingOldest(16))
        let commands = Task { await process(requests) }
        defer {
            commands.cancel()
            pending.finish()
            channel.disconnect()
        }

        while let frame = try? channel.read() {
            switch frame {
            case .control(.clipboard(let reply)):
                guard reply.key.attachment == attachment else { return }
                _ = workspace.clipboard.reply(reply)
            case .control(let request):
                guard case .enqueued = pending.yield(request) else { return }
            case .pane:
                return
            }
        }
    }

    private func process(_ requests: AsyncStream<GUIControl>) async {
        defer {
            workspace.clipboard.cancel(attachment: attachment)
            channel.disconnect()
        }
        guard var changes = await subscribe() else { return }
        defer { changes.cancel() }
        workspace.clipboard.attach(attachment) { [channel] event in
            channel.enqueue(.control(.clipboard(event)))
        }
        for await request in requests {
            guard !Task.isCancelled else { return }
            switch request {
            case .command(let command):
                do {
                    try await workspace.execute(command, attachment: attachment)
                } catch {
                    let reason = error as? WorkspaceError ?? .invalidOperation
                    guard channel.enqueue(.control(.rejected(command.id, reason))) else { return }
                }
            case .resync:
                changes.cancel()
                await changes.value
                guard let fresh = await subscribe() else { return }
                changes = fresh
            case .focus(let pane, let sequence):
                await workspace.focus(pane, attachment: attachment)
                if let pane { await workspace.review(pane, through: sequence, attachment: attachment) }
            case .clipboard:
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
