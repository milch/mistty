import Foundation
import GhosttyKit

@MainActor
final class NativeRemoteSurface {
    private final class Callbacks {
        let write: @MainActor (Data) -> Void
        var deferredGeometry: ghostty_surface_size_s?
        var deferGeometry = false
        let geometry: @MainActor (ghostty_surface_size_s) -> Void

        init(write: @escaping @MainActor (Data) -> Void,
             geometry: @escaping @MainActor (ghostty_surface_size_s) -> Void) {
            self.write = write
            self.geometry = geometry
        }
    }

    let surface: ghostty_surface_t
    private let callbacks: Callbacks
    #if MISTTY_PROFILE
    var startHistory = false
    var transferTime: UInt64 = 0
    private(set) var initializeTime: UInt64 = 0
    private(set) var historyTime: UInt64 = 0
    #endif
    private var history: Data?
    var historyPending: Bool { history != nil }

    enum HistoryStep: Equatable {
        case page(Int), image(Int), finish
    }

    enum HistoryError: Error {
        case invalidSnapshot
    }

    init?(app: ghostty_app_t, config: ghostty_surface_config_s, snapshot: Data, progressive: Bool = false,
          write: @escaping @MainActor (Data) -> Void,
          geometry: @escaping @MainActor (ghostty_surface_size_s) -> Void) {
        let callbacks = Callbacks(write: write, geometry: geometry)
        callbacks.deferGeometry = progressive
        var table = ghostty_remote_callbacks_s(
            context: Unmanaged.passUnretained(callbacks).toOpaque(),
            write: { context, bytes, count in
                guard let context, let bytes else { return }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                let copied = Data(bytes: bytes, count: count)
                MainActor.assumeIsolated { callbacks.write(copied) }
            },
            geometry: { context, proposal in
                guard let context else { return }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated {
                    if callbacks.deferGeometry { callbacks.deferredGeometry = proposal }
                    else { callbacks.geometry(proposal) }
                }
            }
        )
        var config = config
        #if MISTTY_PROFILE
        let start = DispatchTime.now().uptimeNanoseconds
        #endif
        var consumed = 0
        guard let surface = snapshot.withUnsafeBytes({ raw in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            if progressive {
                return ghostty_surface_new_remote_ready(app, &config, start, raw.count, &table, &consumed)
            }
            return ghostty_surface_new_remote(app, &config, start, raw.count, &table)
        }) else { return nil }
        #if MISTTY_PROFILE
        initializeTime = DispatchTime.now().uptimeNanoseconds - start
        #endif
        self.callbacks = callbacks
        self.surface = surface
        if progressive { history = snapshot.dropFirst(consumed) }
    }

    isolated deinit {
        withExtendedLifetime(callbacks) { ghostty_surface_free(surface) }
    }

    @discardableResult
    func copySelection(to destination: (String) -> Void) -> Bool {
        var selection = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &selection) else { return false }
        defer { ghostty_surface_free_text(surface, &selection) }
        guard let text = selection.text, selection.text_len > 0 else { return false }
        let bytes = UnsafeRawBufferPointer(start: text, count: Int(selection.text_len))
        destination(String(decoding: bytes, as: UTF8.self))
        return true
    }

    @discardableResult
    func advanceHistory() throws -> HistoryStep {
        guard let history else { throw HistoryError.invalidSnapshot }
        #if MISTTY_PROFILE
        let start = DispatchTime.now().uptimeNanoseconds
        defer { historyTime += DispatchTime.now().uptimeNanoseconds - start }
        #endif
        let result = history.withUnsafeBytes { raw in
            ghostty_surface_remote_history(surface, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, true)
        }
        switch result.status {
        case GHOSTTY_HISTORY_PAGE, GHOSTTY_HISTORY_IMAGE:
            self.history = history.dropFirst(result.consumed)
            return result.status == GHOSTTY_HISTORY_PAGE ? .page(result.count) : .image(result.count)
        case GHOSTTY_HISTORY_FINISH:
            self.history = nil
            callbacks.deferGeometry = false
            if let size = callbacks.deferredGeometry {
                callbacks.deferredGeometry = nil
                callbacks.geometry(size)
            }
            return .finish
        default:
            self.history = nil
            throw HistoryError.invalidSnapshot
        }
    }

    func feed(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            ghostty_surface_remote_feed(surface, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    func resize(columns: UInt16, rows: UInt16, pixelWidth: UInt32, pixelHeight: UInt32) -> Bool {
        guard columns > 0, rows > 0, Int(columns) * Int(rows) <= 1_048_576,
              pixelWidth <= UInt16.max, pixelHeight <= UInt16.max else { return false }
        var size = ghostty_surface_size_s()
        size.columns = columns
        size.rows = rows
        size.width_px = pixelWidth
        size.height_px = pixelHeight
        return ghostty_surface_remote_resize(surface, size)
    }
}
