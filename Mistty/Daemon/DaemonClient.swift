import AppKit
import Foundation
import MisttyShared

@MainActor
final class DaemonClient {
    private typealias Channel = AttachmentChannel<GUIControl, DaemonControl>
    private var channel: Channel?
    private var replica: WorkspaceReplica?
    private var welcome: Welcome?
    private var inboxes: [PaneIdentity: Inbox] = [:]
    private var buffered = 0
    var viewport: ((PaneCursor) -> String?)?
    var onReload: ((UInt64?) -> Void)?

    @MainActor
    private final class Inbox {
        let generation = UUID()
        var cursor: PaneCursor?
        var frames: [PaneFrame?] = []
        var head = 0
        var cost = 0
        var waiting: CheckedContinuation<PaneFrame?, Error>?
    }

    var clipboard: Clipboard?

    func attach(welcome: Welcome, connection: FileHandle, replica: WorkspaceReplica) async throws {
        guard channel == nil,
              welcome.attachment != nil, welcome.version == 1, welcome.codec == Handshake.codec,
              !replica.isAttached else {
            throw RemoteSurface.Failure.invalidStream
        }
        let channel = try Channel(socket: connection)
        self.channel = channel
        do {
            let frame = try await Self.next(channel, deadline: .now() + 10)
            try Task.checkCancellation()
            guard self.channel === channel, case .control(.snapshot(let initial)) = frame else {
                throw RemoteSurface.Failure.invalidStream
            }
            self.replica = replica
            self.welcome = welcome
            try replica.attach(initial) { control in
                guard channel.enqueue(.control(control)) else {
                    channel.disconnect()
                    return false
                }
                return true
            }
        } catch {
            if self.channel === channel { disconnect() }
            throw error
        }
        Task { [weak self] in
            do {
                while true {
                    let frame = try await Self.next(channel)
                    guard let self, self.channel === channel else { return }
                    try receive(frame, replica: replica)
                }
            } catch {
                if self?.channel === channel { self?.disconnect() }
            }
        }
    }

    private static func next(_ channel: Channel, deadline: DispatchTime? = nil) async throws -> AttachmentFrame<DaemonControl> {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result { try channel.read(deadline: deadline) })
                }
            }
        } onCancel: {
            channel.disconnect()
        }
    }

    private func receive(_ frame: AttachmentFrame<DaemonControl>, replica: WorkspaceReplica) throws {
        switch frame {
        case .control(.snapshot(let snapshot)): try replica.replace(snapshot)
        case .control(.change(let change)): try replica.apply(change)
        case .control(.rejected(let id, let error)): try replica.reject(id, error: error)
        case .control(.clipboard(let event)):
            if let clipboard { clipboard.receive(event) }
            else if case .request(let request) = event {
                guard channel?.enqueue(.control(.clipboard(ClipboardReply(request, .deny)))) == true else {
                    throw RemoteSurface.Failure.disconnected
                }
            }
        case .control(.reloaded(let revision)): onReload?(revision)
        case .control(.reloadFailed): onReload?(nil)
        case .control(.viewport(let id, let cursor)):
            let current = inboxes[cursor.pane]?.cursor == cursor
            let text = current ? viewport?(cursor) : nil
            let value = (text?.utf8.count ?? 0) <= PaneFrame.maxChunk ? text : nil
            if channel?.enqueue(.control(.viewport(id, cursor, value))) != true, value != nil {
                _ = channel?.enqueue(.control(.viewport(id, cursor, nil)))
            }
        case .pane(let frame):
            let cursor = frame.cursor
            guard let inbox = inboxes[cursor.pane], inbox.generation == cursor.generation,
                  cursor.epoch == welcome?.epoch else { return }
            if case .published = frame.kind { inbox.cursor = cursor }
            if let waiting = inbox.waiting {
                inbox.waiting = nil
                waiting.resume(returning: frame)
                return
            }
            let cost = frame.bytes.count + 512
            guard inbox.cost + cost <= 4 * 1024 * 1024, buffered + cost <= 16 * 1024 * 1024 else {
                unsubscribe(cursor.pane)
                return
            }
            inbox.frames.append(frame)
            inbox.cost += cost
            buffered += cost
        }
    }

    func subscribe(_ pane: PaneIdentity) async throws -> AsyncThrowingStream<PaneFrame, Error> {
        guard let channel, inboxes[pane] == nil, let welcome else { throw RemoteSurface.Failure.invalidStream }
        let inbox = Inbox()
        guard channel.enqueue(.control(.subscribe(pane, generation: inbox.generation))) else {
            throw RemoteSurface.Failure.disconnected
        }
        inboxes[pane] = inbox
        return AsyncThrowingStream(unfolding: { [weak self] in
            guard let self else { return nil }
            return try await withTaskCancellationHandler {
                try await self.next(pane, inbox: inbox, epoch: welcome.epoch)
            } onCancel: {
                Task { @MainActor in
                    if self.inboxes[pane] === inbox { self.unsubscribe(pane) }
                }
            }
        })
    }

    private func next(_ pane: PaneIdentity, inbox: Inbox, epoch: UUID) async throws -> PaneFrame? {
        try Task.checkCancellation()
        guard inboxes[pane] === inbox, welcome?.epoch == epoch else { throw RemoteSurface.Failure.disconnected }
        guard inbox.waiting == nil else { throw RemoteSurface.Failure.invalidStream }
        if inbox.frames.isEmpty {
            return try await withCheckedThrowingContinuation { inbox.waiting = $0 }
        }
        guard let frame = inbox.frames[inbox.head] else { throw RemoteSurface.Failure.invalidStream }
        inbox.frames[inbox.head] = nil
        inbox.head += 1
        if inbox.head * 2 >= inbox.frames.count {
            inbox.frames.removeFirst(inbox.head)
            inbox.head = 0
        }
        let cost = frame.bytes.count + 512
        inbox.cost -= cost
        buffered -= cost
        return frame
    }

    func unsubscribe(_ pane: PaneIdentity) {
        guard let inbox = inboxes.removeValue(forKey: pane) else { return }
        clipboard?.hide(pane)
        inbox.waiting?.resume(returning: nil)
        inbox.waiting = nil
        buffered -= inbox.cost
        inbox.frames.removeAll()
        if channel?.enqueue(.control(.unsubscribe(pane, generation: inbox.generation))) == false {
            channel?.disconnect()
        }
    }

    private func control(_ request: GUIControl) {
        if channel?.enqueue(.control(request)) == false { channel?.disconnect() }
    }

    func reportFocus(_ pane: PaneIdentity?, through sequence: UInt64) {
        control(.focus(pane, through: sequence))
    }

    func reply(_ decision: ClipboardReply) {
        guard decision.key.attachment == welcome?.attachment else { return }
        control(.clipboard(decision))
    }

    func reloadConfig() { control(.reload) }

    func send(_ frame: PaneFrame) -> Bool {
        guard let channel, inboxes[frame.cursor.pane]?.cursor == frame.cursor else { return false }
        guard channel.enqueue(.pane(frame)) else {
            unsubscribe(frame.cursor.pane)
            return false
        }
        return true
    }

    func flushReady() async throws {
        guard let channel, await channel.flush(), self.channel === channel else {
            throw RemoteSurface.Failure.disconnected
        }
    }

    func disconnect() {
        clipboard?.disconnect()
        clipboard = nil
        channel?.disconnect()
        channel = nil
        welcome = nil
        for pane in inboxes.keys { unsubscribe(pane) }
        let old = replica
        replica = nil
        old?.disconnect()
    }

    isolated deinit { disconnect() }
}

extension DaemonClient {
    @MainActor
    final class Clipboard {
        typealias Choice = ClipboardPermissionCoordinator.Choice
        typealias Prompt = (ClipboardRequest, @escaping (Choice) -> Void) -> NSWindow?

        private struct Pending {
            let request: ClipboardRequest
            var sheet: NSWindow?
            var choice: Choice?
        }

        private let attachment: UUID
        private let coordinator = ClipboardPermissionCoordinator()
        private var pending: [UUID: Pending] = [:]
        private var connected = true
        private let config: () -> MisttyConfig
        private let visible: (PaneIdentity) -> Bool
        private let read: () -> String?
        private let write: (String) -> Void
        private let prompt: Prompt
        private let reply: (ClipboardReply) -> Void

        init(attachment: UUID, config: @escaping () -> MisttyConfig = { MisttyConfig.current },
             visible: @escaping (PaneIdentity) -> Bool = { _ in true },
             read: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) },
             write: @escaping (String) -> Void = {
                 NSPasteboard.general.clearContents()
                 NSPasteboard.general.setString($0, forType: .string)
             },
             prompt: @escaping Prompt, reply: @escaping (ClipboardReply) -> Void) {
            self.attachment = attachment
            self.config = config
            self.visible = visible
            self.read = read
            self.write = write
            self.prompt = prompt
            self.reply = reply
        }

        convenience init(attachment: UUID, window: @escaping (PaneIdentity) -> NSWindow?,
                         reply: @escaping (ClipboardReply) -> Void) {
            self.init(attachment: attachment, visible: { window($0) != nil }, prompt: { request, complete in
                guard let target = window(request.key.pane), target.attachedSheet == nil else {
                    complete(.denyOnce)
                    return nil
                }
                return ClipboardPermissionCoordinator.shared.presentPrompt(
                    executable: request.key.process.executable, on: target, completion: complete)
            }, reply: reply)
        }

        func receive(_ event: ClipboardEvent) {
            guard connected else { return }
            switch event {
            case .request(let request):
                let key = request.key
                guard key.attachment == attachment, pending[key.id] == nil else { return }
                guard visible(key.pane), pending.count < 32 else { reply(ClipboardReply(request, .deny)); return }
                pending[key.id] = Pending(request: request)
                if case .write(let bytes) = request.operation {
                    answer(request, bytes.count <= ClipboardRequest.maxBytes ? .allowOnce : .denyOnce)
                    return
                }
                switch policy(key) {
                case .allow: answer(request, .allowOnce)
                case .deny: answer(request, .denyOnce)
                case .prompt:
                    let sheet = prompt(request) { [weak self] choice in
                        guard let self else { return }
                        self.answer(request, self.policy(key) == .deny ? .denyOnce : choice)
                    }
                    pending[key.id]?.sheet = sheet
                }
            case .finished(let key, let accepted):
                finish(key, accepted: accepted)
            case .closed(let id, let session):
                guard id == attachment else { return }
                for item in pending.values where item.request.key.session == session {
                    finish(item.request.key, accepted: false)
                }
                coordinator.clearSession(session)
            }
        }

        private func policy(_ key: ClipboardRequest.Key) -> ClipboardReadMode {
            coordinator.decision(forExecutable: key.process.executable, sessionID: key.session, config: config())
        }

        private func answer(_ request: ClipboardRequest, _ choice: Choice) {
            let id = request.key.id
            guard connected, let item = pending[id], item.choice == nil else { return }
            let choice = visible(request.key.pane) ? choice : .denyOnce
            pending[id]?.choice = choice
            let persistence: ClipboardDecision.Persistence
            switch choice {
            case .denyOnce, .denyAlways:
                reply(ClipboardReply(request, .deny, persistDenial: choice == .denyAlways))
                return
            case .allowOnce: persistence = .once
            case .allowAlways: persistence = .always
            case .allowSession: persistence = .session
            }
            var data: Data?
            var available = false
            if case .read(let text, let list) = request.operation {
                if let value = read(), !value.isEmpty {
                    available = list
                    if text, value.utf8.count <= ClipboardRequest.maxBytes { data = Data(value.utf8) }
                }
                if data == nil && !list {
                    pending[id]?.choice = .denyOnce
                    reply(ClipboardReply(request, .deny))
                    return
                }
            }
            reply(ClipboardReply(request, .allow(text: data, available: available, persistence: persistence)))
        }

        private func finish(_ key: ClipboardRequest.Key, accepted: Bool) {
            guard pending[key.id]?.request.key == key, let item = pending.removeValue(forKey: key.id) else { return }
            if let sheet = item.sheet { sheet.sheetParent?.endSheet(sheet) }
            guard accepted, visible(key.pane), let choice = item.choice else { return }
            let result = coordinator.applyChoice(choice, executable: key.process.executable, sessionID: key.session)
            if let rule = result.persist { coordinator.persist(rule) }
            if case .write(let bytes) = item.request.operation, result.allowed {
                write(String(decoding: bytes, as: UTF8.self))
            }
        }

        func hide(_ pane: PaneIdentity) {
            for item in pending.values where item.request.key.pane == pane {
                finish(item.request.key, accepted: false)
                if item.choice == nil { reply(ClipboardReply(item.request, .deny)) }
            }
        }

        func disconnect() {
            connected = false
            for item in pending.values { finish(item.request.key, accepted: false) }
            coordinator.clearOverrides()
        }
    }
}
