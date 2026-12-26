import Foundation
internal import GhosttyVt
import MisttyShared

enum TerminalEffect: Sendable {
    case bell
    case title(String)
    case pwd(URL?)
    case notification(String, String)
    case progress(TerminalProgress?)
    case geometry(GridSize)

    private static func isLocalHost(_ host: String) -> Bool {
        let name = host.lowercased()
        if name.isEmpty || name == "localhost" { return true }
        var hostname = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        if gethostname(&hostname, hostname.count) == 0 {
            let shellHost = String(decoding: hostname.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if name == shellHost.lowercased() { return true }
        }
        return name == ProcessInfo.processInfo.hostName.lowercased()
    }

    static func workingDirectory(_ value: String) -> TerminalEffect? {
        if value.isEmpty { return .pwd(nil) }
        let prefix = "kitty-shell-cwd://"
        let path: String
        if value.hasPrefix("/") {
            path = value
        } else if value.hasPrefix(prefix) {
            let location = value.dropFirst(prefix.count)
            guard let slash = location.firstIndex(of: "/"), slash != location.startIndex,
                  isLocalHost(String(location[..<slash]))
            else { return nil }
            path = String(location[slash...])
        } else {
            guard let url = URL(string: value), url.isFileURL, url.path.hasPrefix("/"),
                  isLocalHost(url.host ?? "")
            else { return nil }
            path = url.path
        }
        return .pwd(URL(filePath: path, directoryHint: .isDirectory))
    }

    var kind: Kind {
        switch self {
        case .bell: .bell
        case .title: .title
        case .pwd: .pwd
        case .notification: .notification
        case .progress: .progress
        case .geometry: .geometry
        }
    }

    enum Kind { case bell, title, pwd, notification, progress, geometry }
}

private extension GhosttyString {
    var copied: String {
        String(decoding: UnsafeBufferPointer(start: ptr, count: min(len, 4096)), as: UTF8.self)
    }
}

public final class HeadlessTerminal {
    public enum Failure: Error {
        case invalidConfiguration, vt, continuationUnavailable, snapshotTooLarge, invalidSnapshot
    }

    public static let maximumContinuation = 65 * 1024 * 1024
    private let terminal: GhosttyTerminal
    private var effects: [TerminalEffect] = []
    private var focused = false
    private var outstandingPastes = 0
    private var clipboardReadDenied = false
    private var clipboardWriteDenied = false
    var clipboard: (ClipboardRequest.Operation, Bool) -> ClipboardDecision = { _, _ in .deny }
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
        let size: GhosttyTerminalSizeFn = { terminal, _, report in
            var columns: UInt16 = 0, rows: UInt16 = 0
            var width: UInt32 = 0, height: UInt32 = 0
            guard let report,
                  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLS, &columns) == GHOSTTY_SUCCESS,
                  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows) == GHOSTTY_SUCCESS,
                  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_WIDTH_PX, &width) == GHOSTTY_SUCCESS,
                  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_HEIGHT_PX, &height) == GHOSTTY_SUCCESS,
                  columns > 0, rows > 0 else { return false }
            report.pointee = GhosttySizeReportSize(rows: rows, columns: columns,
                                                   cell_width: width / UInt32(columns),
                                                   cell_height: height / UInt32(rows))
            return true
        }
        let scheme: GhosttyTerminalColorSchemeFn = { terminal, _, scheme in
            guard let scheme else { return false }
            var background = GhosttyColorRgb()
            let light = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT,
                                             &background) == GHOSTTY_SUCCESS &&
                ghostty_color_perceived_luminance(&background) > 0.5
            scheme.pointee = light ? GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK
            return true
        }
        let write: GhosttyTerminalWritePtyFn = { _, context, bytes, count in
            guard let context, let bytes else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            owner.replies.append(Data(bytes: bytes, count: count))
        }
        let title: GhosttyTerminalTitleChangedFn = { terminal, context in
            var value = GhosttyString()
            guard let context, ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_TITLE, &value) == GHOSTTY_SUCCESS
            else { return }
            Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue().effects.append(.title(value.copied))
        }
        let pwd: GhosttyTerminalPwdChangedFn = { terminal, context in
            var value = GhosttyString()
            guard let context, ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_PWD, &value) == GHOSTTY_SUCCESS,
                  value.len < 4096, let effect = TerminalEffect.workingDirectory(value.copied) else { return }
            Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue().effects.append(effect)
        }
        let bell: GhosttyTerminalBellFn = { _, context in
            guard let context else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            if owner.effects.last?.kind != .bell { owner.effects.append(.bell) }
        }
        let notification: GhosttyTerminalDesktopNotificationFn = { _, context, value in
            guard let context, let value,
                  value.pointee.size >= MemoryLayout<GhosttyTerminalDesktopNotification>.size else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            owner.effects.append(.notification(value.pointee.title.copied, value.pointee.body.copied))
        }
        let progress: GhosttyTerminalProgressReportFn = { _, context, report in
            guard let context, let report,
                  report.pointee.size >= MemoryLayout<GhosttyTerminalProgressReport>.size else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            let state = Int(report.pointee.state.rawValue)
            let percent = Int(report.pointee.progress)
            owner.effects.append(.progress(state == 0 ? nil : TerminalProgress(
                state: state, percent: percent >= 0 ? percent : nil)))
        }
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA,
                                            Unmanaged.passUnretained(self).toOpaque()))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                                            unsafeBitCast(write, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SIZE,
                                            unsafeBitCast(size, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
                                            unsafeBitCast(scheme, to: UnsafeRawPointer.self)))
        try installClipboard()
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_BELL,
                                            unsafeBitCast(bell, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_PWD_CHANGED,
                                            unsafeBitCast(pwd, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
                                            unsafeBitCast(notification, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT,
                                            unsafeBitCast(progress, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
                                            unsafeBitCast(title, to: UnsafeRawPointer.self)))
    }

    deinit { ghostty_terminal_free(terminal) }

    public func drainReplies() -> [Data] {
        defer { replies.removeAll() }
        return replies
    }

    public func drainTitles() -> [String] {
        drainEffects().compactMap { if case .title(let title) = $0 { title } else { nil } }
    }

    func drainEffects() -> [TerminalEffect] {
        defer { effects.removeAll() }
        return effects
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
            }
        }
    }

    #if MISTTY_PROFILE
    func historyRows() throws -> Int {
        var count = 0
        try Self.check(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &count))
        return count
    }
    #endif

    package func configure(_ policy: TerminalPolicy, updateDisplay: Bool = true) throws {
        clipboardReadDenied = policy.clipboardReadDenied
        clipboardWriteDenied = policy.clipboardWriteDenied
        var style = switch policy.cursorStyle {
        case "bar": GHOSTTY_TERMINAL_CURSOR_STYLE_BAR
        case "underline": GHOSTTY_TERMINAL_CURSOR_STYLE_UNDERLINE
        case "block_hollow": GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK_HOLLOW
        default: GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK
        }
        var blink = policy.blink
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style))
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink))
        guard updateDisplay else { return }
        try applyColors(policy.colors)
        var bytes = policy.scrollbackBytes
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes))
        if var lines = policy.scrollbackLines {
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines))
        } else {
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, nil))
        }
    }

    private func applyColors(_ colors: TerminalColors) throws {
        func parse(_ value: String) -> GhosttyColorRgb? {
            var rgb = GhosttyColorRgb()
            return ghostty_color_parse(value, value.utf8.count, &rgb) == GHOSTTY_SUCCESS ? rgb : nil
        }

        var foreground = parse(colors.foreground) ?? GhosttyColorRgb(r: 255, g: 255, b: 255)
        var background = parse(colors.background) ?? GhosttyColorRgb(r: 40, g: 44, b: 52)
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground))
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background))
        if var cursor = parse(colors.cursor) {
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor))
        } else {
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, nil))
        }

        var palette = Array(repeating: GhosttyColorRgb(), count: 256)
        ghostty_color_palette_default(&palette)
        var mask = GhosttyColorPaletteMask()
        var modified = false
        for entry in colors.palette {
            var index: UInt8 = 0
            var rgb = GhosttyColorRgb()
            guard ghostty_color_parse_palette_entry(entry, entry.utf8.count, &index, &rgb) == GHOSTTY_SUCCESS
            else { continue }
            palette[Int(index)] = rgb
            withUnsafeMutableBytes(of: &mask.bits) { $0[Int(index) / 8] |= 1 << (index % 8) }
            modified = true
        }
        if modified, colors.generate {
            palette.withUnsafeMutableBufferPointer { buffer in
                ghostty_color_palette_generate(buffer.baseAddress, &mask, &background, &foreground,
                                               colors.harmonious, buffer.baseAddress)
            }
        }
        try palette.withUnsafeBufferPointer {
            try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, $0.baseAddress))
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

private extension GhosttyString {
    var copiedData: Data { ptr.map { Data(bytes: $0, count: len) } ?? Data() }
}

extension HeadlessTerminal {
    private func installClipboard() throws {
        let read: GhosttyTerminalClipboardReadFn = { _, context, request in
            guard let context, let request, request.pointee.size >= MemoryLayout<GhosttyClipboardRead>.size else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            owner.readClipboard(request)
        }
        let write: GhosttyTerminalClipboardWriteFn = { _, context, request in
            guard let context, let request, request.pointee.size >= MemoryLayout<GhosttyClipboardWrite>.size else { return }
            let owner = Unmanaged<HeadlessTerminal>.fromOpaque(context).takeUnretainedValue()
            owner.writeClipboard(request)
        }
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ,
                                            unsafeBitCast(read, to: UnsafeRawPointer.self)))
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                                            unsafeBitCast(write, to: UnsafeRawPointer.self)))
        var maximum = ClipboardRequest.maxBytes
        try Self.check(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_MAX_BYTES, &maximum))
    }

    private func writeClipboard(_ request: UnsafePointer<GhosttyClipboardWrite>) {
        let write = request.pointee
        var reply = GhosttyClipboardWriteReply()
        reply.size = MemoryLayout<GhosttyClipboardWriteReply>.size
        reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED
        defer { write.reply?(request, &reply) }
        guard !clipboardWriteDenied, write.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD else { return }
        let items = UnsafeBufferPointer(start: write.contents, count: write.contents_len)
        let textTypes = ["text/plain;charset=utf-8", "UTF8_STRING", "TEXT", "STRING"]
        let text = items.first { $0.mime.copied == "text/plain" } ?? items.first { textTypes.contains($0.mime.copied) }
        guard let text, text.data.len <= ClipboardRequest.maxBytes,
              case .allow = clipboard(.write(text.data.copiedData), false) else { return }
        reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
    }

    private func readClipboard(_ request: UnsafePointer<GhosttyClipboardRead>) {
        let read = request.pointee
        var reply = GhosttyClipboardReadReply()
        reply.size = MemoryLayout<GhosttyClipboardReadReply>.size
        reply.result = GHOSTTY_CLIPBOARD_READ_RESULT_DENIED
        let requested = UnsafeBufferPointer(start: read.mimes, count: read.mimes_len)
        let text = requested.contains { $0.copied == "text/plain" }
        let granted = read.granted && outstandingPastes == 1
        if read.granted, outstandingPastes > 0 { outstandingPastes -= 1 }
        guard !clipboardReadDenied, read.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD, text || read.list,
              case let .allow(payload, available, _) = clipboard(.read(text: text, list: read.list), granted)
        else { read.reply?(request, &reply); return }
        reply.result = GHOSTTY_CLIPBOARD_READ_RESULT_SUCCESS
        withTextMime { mime in
            (payload ?? Data()).withUnsafeBytes { bytes in
                let data = GhosttyString(ptr: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count)
                var item = GhosttyClipboardContent(mime: mime.pointee, data: data)
                withUnsafePointer(to: &item) { item in
                    if text && payload != nil { reply.contents = item; reply.contents_len = 1 }
                    if read.list && available { reply.available = mime; reply.available_len = 1 }
                    read.reply?(request, &reply)
                }
            }
        }
    }

    private func withTextMime<T>(_ body: (UnsafePointer<GhosttyString>) throws -> T) rethrows -> T {
        try "text/plain".utf8CString.withUnsafeBytes { bytes in
            var mime = GhosttyString(ptr: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count - 1)
            return try withUnsafePointer(to: &mime, body)
        }
    }

    private func mode(_ value: UInt16) -> Bool {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(value, false), value: false)
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS && mode.value
    }

    func focus(_ focused: Bool) {
        guard self.focused != focused else { return }
        self.focused = focused
        if mode(1004) { replies.append(Data((focused ? "\u{1B}[I" : "\u{1B}[O").utf8)) }
    }

    func paste(_ text: Data) throws -> Bool {
        guard !text.isEmpty, text.count <= ClipboardRequest.maxBytes else { throw Failure.invalidConfiguration }
        var written = false
        try withTextMime { mime in
            try text.withUnsafeBytes { bytes in
                var data = GhosttyString(ptr: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count)
                try withUnsafeMutablePointer(to: &data) { pointer in
                    var paste = GhosttyPaste()
                    paste.size = MemoryLayout<GhosttyPaste>.size
                    paste.location = GHOSTTY_CLIPBOARD_LOCATION_STANDARD
                    paste.source = GHOSTTY_PASTE_SOURCE_CLIPBOARD
                    paste.mimes = mime
                    paste.mimes_len = 1
                    paste.reader = GhosttyMimeReader(read: { context, _, writer in
                        guard let value = context?.assumingMemoryBound(to: GhosttyString.self).pointee else { return false }
                        return writer.write?(writer.userdata, value.ptr, value.len) == true
                    }, userdata: UnsafeMutableRawPointer(pointer))
                    paste.allow_unsafe = true
                    try Self.check(ghostty_terminal_paste(terminal, &paste, &written))
                }
            }
        }
        guard written, mode(5522) else { return false }
        outstandingPastes += 1
        return outstandingPastes == 1
    }
}
