import Foundation

public struct PaneCursor: Codable, Equatable, Sendable {
    public let epoch: UUID
    public let pane: PaneIdentity
    public let generation: UUID
    public let sequence: UInt64

    public init(epoch: UUID, pane: PaneIdentity, generation: UUID, sequence: UInt64) {
        self.epoch = epoch
        self.pane = pane
        self.generation = generation
        self.sequence = sequence
    }

    public func at(_ sequence: UInt64) -> Self {
        Self(epoch: epoch, pane: pane, generation: generation, sequence: sequence)
    }
}

public enum PaneEvent: Sendable {
    case output(Data)
    case geometry(GridSize)
    case policy(revision: UInt64)
}

public struct SnapshotCut: Sendable {
    public let cursor: PaneCursor
    public let size: GridSize
    public let configRevision: UInt64
    public let bytes: Data

    public init(cursor: PaneCursor, size: GridSize, configRevision: UInt64, bytes: Data) {
        self.cursor = cursor
        self.size = size
        self.configRevision = configRevision
        self.bytes = bytes
    }
}

public struct PaneFrame: Sendable, Equatable {
    public static let maxChunk = 256 * 1024
    public static let maxSnapshot = 128 * 1024 * 1024
    private static let maxMetadata = 4096
    public static let maxSize = 4 + maxMetadata + maxChunk

    public enum Reason: String, Codable, Sendable {
        case overflow, snapshotTooLarge, continuationUnavailable, terminalFailure, writerFailure
    }

    public enum Kind: Codable, Equatable, Sendable {
        case published
        case snapshotHeader(size: GridSize, configRevision: UInt64, byteCount: Int)
        case snapshotChunk(offset: Int)
        case snapshotEnd(token: UUID)
        case output
        case geometry(GridSize)
        case policy(revision: UInt64)
        case resync(Reason)
        case ready(attachment: UUID, token: UUID)
        case input(attachment: UUID)
        case paste(attachment: UUID)
        case resize(attachment: UUID, size: GridSize)
    }

    private struct Metadata: Codable {
        let cursor: PaneCursor
        let kind: Kind
        let length: Int
    }

    public let cursor: PaneCursor
    public let kind: Kind
    public private(set) var bytes: Data
    public private(set) var lastSequence: UInt64

    public init(cursor: PaneCursor, kind: Kind, bytes: Data = Data()) {
        self.cursor = cursor
        self.kind = kind
        self.bytes = bytes
        self.lastSequence = cursor.sequence
    }

    package mutating func appendOutput(_ data: Data, sequence: UInt64) -> Bool {
        guard case .output = kind, !data.isEmpty, lastSequence < .max, sequence == lastSequence + 1,
              bytes.count <= Self.maxChunk - data.count else { return false }
        bytes.append(data)
        lastSequence = sequence
        return true
    }

    private func validate() throws {
        let valid: Bool
        switch kind {
        case .snapshotChunk(let offset):
            valid = offset >= 0 && offset <= Self.maxSnapshot - bytes.count && !bytes.isEmpty
        case .input, .paste, .output:
            valid = !bytes.isEmpty
        case .snapshotHeader(_, _, let count):
            valid = (1...Self.maxSnapshot).contains(count) && bytes.isEmpty
        default:
            valid = bytes.isEmpty
        }
        guard valid && bytes.count <= Self.maxChunk else { throw CocoaError(.fileReadCorruptFile) }
    }

    private enum Tag: UInt8 {
        case output = 0x81, input, paste, snapshotChunk, outputBatch
    }

    public func payload(compact: Bool = true) throws -> Data {
        var data = Data()
        try appendPayload(to: &data, compact: compact)
        return data
    }

    package func appendPayload(to data: inout Data, compact: Bool) throws {
        try validate()
        if compact, !bytes.isEmpty {
            let tag: Tag
            switch kind {
            case .output: tag = lastSequence == cursor.sequence ? .output : .outputBatch
            case .input: tag = .input
            case .paste: tag = .paste
            case .snapshotChunk: tag = .snapshotChunk
            default: throw CocoaError(.fileWriteUnknown)
            }
            data.reserveCapacity(data.count + 85 + bytes.count)
            func append<T>(_ value: T) {
                withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
            }
            data.append(tag.rawValue)
            append(UInt32(bytes.count).bigEndian)
            append(cursor.epoch.uuid)
            append(Int64(cursor.pane.id).bigEndian)
            append(cursor.pane.instance.uuid)
            append(cursor.generation.uuid)
            append(cursor.sequence.bigEndian)
            switch kind {
            case .output where tag == .outputBatch: append(lastSequence.bigEndian)
            case .input(let id), .paste(let id): append(id.uuid)
            case .snapshotChunk(let offset): append(UInt32(offset).bigEndian)
            default: break
            }
            data.append(bytes)
            return
        }
        guard lastSequence == cursor.sequence else { throw CocoaError(.fileWriteUnknown) }
        let metadata = try JSONEncoder().encode(Metadata(cursor: cursor, kind: kind, length: bytes.count))
        guard metadata.count <= Self.maxMetadata else { throw CocoaError(.fileWriteOutOfSpace) }
        withUnsafeBytes(of: UInt32(metadata.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(metadata)
        data.append(bytes)
    }

    private static func compactFrame(_ payload: Data, tag: Tag) throws -> Self {
        let size: Int
        switch tag {
        case .output: size = 69
        case .outputBatch: size = 77
        case .input, .paste: size = 85
        case .snapshotChunk: size = 73
        }
        guard payload.count >= size else { throw CocoaError(.fileReadCorruptFile) }
        return try payload.withUnsafeBytes { raw in
            func uuid(_ offset: Int) -> UUID {
                UUID(uuid: raw.loadUnaligned(fromByteOffset: offset, as: uuid_t.self))
            }
            let count = Int(raw.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian)
            guard count == payload.count - size else { throw CocoaError(.fileReadCorruptFile) }
            let pane = PaneIdentity(id: Int(raw.loadUnaligned(fromByteOffset: 21, as: Int64.self).bigEndian),
                                    instance: uuid(29))
            let sequence = raw.loadUnaligned(fromByteOffset: 61, as: UInt64.self).bigEndian
            let cursor = PaneCursor(epoch: uuid(5), pane: pane, generation: uuid(45), sequence: sequence)
            let kind: Kind
            switch tag {
            case .output, .outputBatch: kind = .output
            case .input: kind = .input(attachment: uuid(69))
            case .paste: kind = .paste(attachment: uuid(69))
            case .snapshotChunk:
                kind = .snapshotChunk(offset: Int(raw.loadUnaligned(fromByteOffset: 69, as: UInt32.self).bigEndian))
            }
            var frame = Self(cursor: cursor, kind: kind, bytes: Data(payload.suffix(count)))
            if tag == .outputBatch {
                let end = raw.loadUnaligned(fromByteOffset: 69, as: UInt64.self).bigEndian
                guard end > sequence, end - sequence < count else { throw CocoaError(.fileReadCorruptFile) }
                frame.lastSequence = end
            }
            return frame
        }
    }

    public init(payload: Data) throws {
        guard (5...Self.maxSize).contains(payload.count) else { throw CocoaError(.fileReadCorruptFile) }
        if let first = payload.first, let tag = Tag(rawValue: first) {
            self = try Self.compactFrame(payload, tag: tag)
            try validate()
            return
        }
        let size = payload.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard size <= Self.maxMetadata, size <= payload.count - 4 else { throw CocoaError(.fileReadCorruptFile) }
        let metadata = try JSONDecoder().decode(Metadata.self, from: payload.dropFirst(4).prefix(size))
        guard metadata.length == payload.count - 4 - size else { throw CocoaError(.fileReadCorruptFile) }
        self.init(cursor: metadata.cursor, kind: metadata.kind, bytes: Data(payload.suffix(metadata.length)))
        try validate()
    }
}
