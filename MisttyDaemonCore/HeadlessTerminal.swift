import Foundation
internal import GhosttyVt
import MisttyShared

public final class HeadlessTerminal {
    public enum Failure: Error {
        case invalidConfiguration, vt, continuationUnavailable, snapshotTooLarge, invalidSnapshot
    }

    public static let maximumContinuation = 65 * 1024 * 1024
    private let terminal: GhosttyTerminal
    private var titleChanged = false
    private var titles: [String] = []
    private var replies: [Data] = []

    private static func check(_ result: GhosttyResult) throws {
        guard result == GHOSTTY_SUCCESS else { throw Failure.vt }
    }

    public convenience init(size: GridSize, limit: Int = maximumContinuation) throws {
        guard size.columns > 0, size.rows > 0, (1...Self.maximumContinuation).contains(limit) else {
            throw Failure.invalidConfiguration
        }
        var handle: GhosttyTerminal?
        try Self.check(ghostty_terminal_new(nil, &handle, size.columns, size.rows))
        guard let handle else { throw Failure.vt }
        try self.init(owning: handle)
        var maximum = limit
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &maximum))
        try resize(size)
    }

    private init(owning handle: GhosttyTerminal) throws {
        terminal = handle
        let write: GhosttyTerminalWritePtyFn = { _, context, bytes, count in
            guard let context, let bytes else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            owner.replies.append(Data(bytes: bytes, count: count))
        }
        let title: GhosttyTerminalTitleChangedFn = { _, context in
            guard let context else { return }
            Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue().titleChanged = true
        }
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA,
                                            Unmanaged.passUnretained(self).toOpaque()))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                                            unsafeBitCast(write, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
                                            unsafeBitCast(title, to: UnsafeRawPointer.self)))
    }

    deinit { ghostty_terminal_free(terminal) }

    public func drainReplies() -> [Data] {
        defer { replies.removeAll() }
        return replies
    }

    public func drainTitles() -> [String] {
        defer { titles.removeAll() }
        return titles
    }

    public func feed(_ bytes: Data) {
        bytes.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            guard let base = buffer.baseAddress else { return }
            var stop = GhosttyTerminalWriteStop()
            stop.size = MemoryLayout.size(ofValue: stop)
            var offset = 0
            while offset < buffer.count {
                let result = ghostty_terminal_vt_write_until(
                    terminal, base + offset, buffer.count - offset,
                    UInt32(GHOSTTY_TERMINAL_BOUNDARY_OSC_END.rawValue), &stop)
                if result == GHOSTTY_NO_VALUE { break }
                precondition(result == GHOSTTY_SUCCESS && stop.consumed > 0)
                offset += stop.consumed
                if titleChanged {
                    titleChanged = false
                    var title = GhosttyString()
                    if ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title) == GHOSTTY_SUCCESS {
                        titles.append(String(decoding: UnsafeBufferPointer(start: title.ptr, count: title.len), as: UTF8.self))
                    }
                }
            }
        }
    }

    public func resize(_ size: GridSize) throws {
        guard size.columns > 0, size.rows > 0 else { throw Failure.invalidConfiguration }
        try Self.check(ghostty_terminal_resize(terminal, size.columns, size.rows,
                                              size.pixelWidth / UInt32(size.columns),
                                              size.pixelHeight / UInt32(size.rows)))
    }

    func gridText(size: GridSize) throws -> String {
        var selection = GhosttySelection()
        selection.size = MemoryLayout<GhosttySelection>.size
        selection.start.size = MemoryLayout<GhosttyGridRef>.size
        selection.end.size = MemoryLayout<GhosttyGridRef>.size
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_ACTIVE
        try Self.check(ghostty_terminal_grid_ref(terminal, point, &selection.start))
        point.value.coordinate = GhosttyPointCoordinate(x: size.columns - 1, y: UInt32(size.rows - 1))
        try Self.check(ghostty_terminal_grid_ref(terminal, point, &selection.end))
        return try withUnsafePointer(to: &selection) { selection in
            var options = GhosttyTerminalSelectionFormatOptions()
            options.size = MemoryLayout<GhosttyTerminalSelectionFormatOptions>.size
            options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
            options.trim = true
            options.unwrap = true
            options.selection = selection
            var bytes: UnsafeMutablePointer<UInt8>?
            var count = 0
            try Self.check(ghostty_terminal_selection_format_alloc(terminal, nil, options, &bytes, &count))
            defer { ghostty_free(nil, bytes, count) }
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }
    }

    public func text() throws -> String {
        var options = GhosttyFormatterTerminalOptions()
        options.size = MemoryLayout.size(ofValue: options)
        options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        options.trim = true
        var formatter: GhosttyFormatter?
        try Self.check(ghostty_formatter_terminal_new(nil, &formatter, terminal, options))
        defer { ghostty_formatter_free(formatter) }
        var bytes: UnsafeMutablePointer<UInt8>?
        var count = 0
        try Self.check(ghostty_formatter_format_alloc(formatter, nil, &bytes, &count))
        defer { ghostty_free(nil, bytes, count) }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    public func snapshot() throws -> Data {
        var data = Data()
        let result = withUnsafeMutablePointer(to: &data) { output in
            let writer = GhosttyWriter(write: { context, bytes, count in
                guard let context, let bytes else { return count == 0 }
                let output = context.assumingMemoryBound(to: Data.self)
                guard count <= 128 * 1024 * 1024 - output.pointee.count else { return false }
                output.pointee.append(bytes, count: count)
                return true
            }, userdata: output)
            return ghostty_snapshot_encode(terminal, writer)
        }
        if result == GHOSTTY_INVALID_VALUE { throw Failure.continuationUnavailable }
        if result == GHOSTTY_IO_ERROR { throw Failure.snapshotTooLarge }
        try Self.check(result)
        return data
    }

    public convenience init(snapshot: Data, limit: Int = maximumContinuation) throws {
        guard (1...Self.maximumContinuation).contains(limit) else { throw Failure.invalidConfiguration }
        let handle = try snapshot.withUnsafeBytes { raw -> GhosttyTerminal in
            let bytes = raw.bindMemory(to: UInt8.self)
            var decoder: GhosttySnapshotDecoder?
            try Self.check(ghostty_snapshot_decoder_new_buf(nil, &decoder, bytes.baseAddress, bytes.count))
            defer { ghostty_snapshot_decoder_free(decoder) }
            var maximum = limit
            var retain = true
            try Self.check(ghostty_snapshot_decoder_set(decoder,
                GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES, &maximum))
            try Self.check(ghostty_snapshot_decoder_set(decoder,
                GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION, &retain))
            var decoded: GhosttyTerminal?
            try Self.check(ghostty_snapshot_decoder_decode(decoder, &decoded))
            guard let decoded else { throw Failure.invalidSnapshot }
            var offset = 0
            guard ghostty_snapshot_decoder_get(decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET,
                                               &offset) == GHOSTTY_SUCCESS, offset == bytes.count else {
                ghostty_terminal_free(decoded)
                throw Failure.invalidSnapshot
            }
            return decoded
        }
        try self.init(owning: handle)
    }
}
