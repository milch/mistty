import Foundation
import MisttyShared

@MainActor
protocol RemoteSurfaceSink: AnyObject {
    func restore(_ snapshot: SnapshotCut, write: @escaping @MainActor (Data) -> Void,
                 geometry: @escaping @MainActor (GridSize) -> Void) -> Bool
    func mount()
    func discard()
    func pasteTooLarge(limit: Int)
    func apply(_ frame: PaneFrame) -> Bool
}

extension GridSize {
    var validForRemoteSurface: Bool {
        columns > 0 && rows > 0 && Int(columns) * Int(rows) <= 1_048_576 &&
            pixelWidth <= UInt16.max && pixelHeight <= UInt16.max
    }
}

@MainActor
final class RemoteSurface {
    enum Failure: Error {
        case invalidStream, jobChanged, disconnected, policyChanged, resync(PaneFrame.Reason)
    }

    private enum Phase {
        case disconnected, header, chunks(GridSize, UInt64, Int), acknowledging, live
    }

    private let sink: RemoteSurfaceSink
    private var phase = Phase.disconnected
    private var cut: PaneCursor?
    private var lastSequence: UInt64 = 0
    private var bytes = Data()
    private var send: ((PaneFrame) -> Bool)?
    private var attachment: UUID?

    init(sink: RemoteSurfaceSink) { self.sink = sink }

    func begin(_ cursor: PaneCursor, attachment: UUID, send: @escaping (PaneFrame) -> Bool) throws {
        guard case .disconnected = phase else { throw Failure.invalidStream }
        if let cut {
            guard cut.epoch == cursor.epoch, cut.pane == cursor.pane else { throw Failure.jobChanged }
            guard cut.generation != cursor.generation, cursor.sequence >= lastSequence else {
                throw Failure.invalidStream
            }
        }
        self.cut = cursor
        lastSequence = cursor.sequence
        self.attachment = attachment
        self.send = send
        phase = .header
    }

    @discardableResult
    func paste(_ text: Data, from cursor: PaneCursor) -> Bool {
        guard case .live = phase, let attachment, let send, cursor == cut,
              !text.isEmpty else { return false }
        guard text.count <= ClipboardRequest.maxBytes else {
            sink.pasteTooLarge(limit: ClipboardRequest.maxBytes)
            return false
        }
        return send(PaneFrame(cursor: cursor, kind: .paste(attachment: attachment), bytes: text))
    }

    func disconnect() {
        phase = .disconnected
        send = nil
        attachment = nil
        bytes = Data()
        sink.discard()
    }

    func accept(_ frame: PaneFrame) throws {
        do {
            try advance(frame)
        } catch {
            disconnect()
            throw error
        }
    }

    private func advance(_ frame: PaneFrame) throws {
        guard let cut, let attachment, let send else { throw Failure.disconnected }
        if case .resync(let reason) = frame.kind, frame.cursor == cut { throw Failure.resync(reason) }
        if case .live = phase {
            guard lastSequence < .max, frame.cursor == cut.at(lastSequence + 1) else {
                throw Failure.invalidStream
            }
            switch frame.kind {
            case .policy:
                lastSequence = frame.cursor.sequence
                throw Failure.policyChanged
            case .geometry(let size):
                guard size.validForRemoteSurface, sink.apply(frame) else { throw Failure.invalidStream }
            case .output:
                guard !frame.bytes.isEmpty, sink.apply(frame) else { throw Failure.invalidStream }
            default: throw Failure.invalidStream
            }
            lastSequence = frame.lastSequence
            return
        }
        guard frame.cursor == cut else { throw Failure.invalidStream }
        switch (phase, frame.kind) {
        case (.header, .snapshotHeader(let size, let revision, let count)):
            guard size.validForRemoteSurface, (1...PaneFrame.maxSnapshot).contains(count) else {
                throw Failure.invalidStream
            }
            phase = .chunks(size, revision, count)

        case (.chunks(_, _, let count), .snapshotChunk(let offset)):
            guard offset == bytes.count, (1...PaneFrame.maxChunk).contains(frame.bytes.count),
                  frame.bytes.count <= count - offset else { throw Failure.invalidStream }
            bytes.append(frame.bytes)

        case (.chunks(let size, let revision, let count), .snapshotEnd(let token)):
            guard bytes.count == count else { throw Failure.invalidStream }
            let snapshot = SnapshotCut(cursor: cut, size: size, configRevision: revision, bytes: bytes)
            bytes = Data()
            guard sink.restore(snapshot, write: { [weak self] data in
                guard let self, case .live = self.phase, self.attachment == attachment,
                      self.cut == cut, !data.isEmpty else { return }
                _ = send(PaneFrame(cursor: cut, kind: .input(attachment: attachment), bytes: data))
            }, geometry: { [weak self] size in
                guard let self, case .live = self.phase, self.attachment == attachment,
                      self.cut == cut, size.validForRemoteSurface else { return }
                _ = send(PaneFrame(cursor: cut, kind: .resize(attachment: attachment, size: size)))
            }) else { throw Failure.invalidStream }
            guard send(PaneFrame(cursor: cut, kind: .ready(attachment: attachment, token: token))) else {
                throw Failure.disconnected
            }
            phase = .acknowledging

        default: throw Failure.invalidStream
        }
    }

    func confirmReady(_ cursor: PaneCursor) throws {
        guard case .acknowledging = phase, cursor == cut else { throw Failure.invalidStream }
        phase = .live
        sink.mount()
    }
}
