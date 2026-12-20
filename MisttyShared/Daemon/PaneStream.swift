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
    public let bytes: Data

    public init(cursor: PaneCursor, kind: Kind, bytes: Data = Data()) {
        self.cursor = cursor
        self.kind = kind
        self.bytes = bytes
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

    public func payload() throws -> Data {
        try validate()
        let metadata = try JSONEncoder().encode(Metadata(cursor: cursor, kind: kind, length: bytes.count))
        guard metadata.count <= Self.maxMetadata else { throw CocoaError(.fileWriteOutOfSpace) }
        var size = UInt32(metadata.count).bigEndian
        var data = Data(bytes: &size, count: 4)
        data.append(metadata)
        data.append(bytes)
        return data
    }

    public init(payload: Data) throws {
        guard (5...Self.maxSize).contains(payload.count) else { throw CocoaError(.fileReadCorruptFile) }
        let size = payload.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard size <= Self.maxMetadata, size <= payload.count - 4 else { throw CocoaError(.fileReadCorruptFile) }
        let metadata = try JSONDecoder().decode(Metadata.self, from: payload.dropFirst(4).prefix(size))
        guard metadata.length == payload.count - 4 - size else { throw CocoaError(.fileReadCorruptFile) }
        self.init(cursor: metadata.cursor, kind: metadata.kind, bytes: Data(payload.suffix(metadata.length)))
        try validate()
    }
}
