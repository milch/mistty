#if MISTTY_PROFILE
import AppKit
import GhosttyKit
import MisttyShared

@MainActor
enum DaemonProfile {
    private static func line(_ index: Int) -> String {
        "row-\(index) compiling module-\(index) from Sources/Package/Feature.swift"
    }

    static func run(_ coordinator: WindowCoordinator, start: UInt64) async throws {
        let replica = coordinator.replica
        guard let active = replica.state.activePane?.identity else { throw POSIXError(.ENOENT) }
        let others = replica.state.panes.map(\.identity).filter { $0 != active }
        for pane in [active] + others {
            let begin = pane == active ? start : DispatchTime.now().uptimeNanoseconds
            if pane != active { try await replica.send(.focusPane(pane)) }
            let view = try await waitForView(coordinator, pane: pane, marker: line(10_024))
            let frame = DispatchTime.now().uptimeNanoseconds - begin
            guard let native = view.remote, native.historyPending == PaneDisplay.progressive else {
                throw POSIXError(.EINVAL)
            }
            let input = DispatchTime.now().uptimeNanoseconds
            view.insertText("ping\n", replacementRange: NSRange(location: NSNotFound, length: 0))
            let live = try await waitForView(coordinator, pane: pane, marker: "pong")
            let latency = DispatchTime.now().uptimeNanoseconds - input
            let progressive = native.historyPending
            guard progressive == PaneDisplay.progressive else { throw POSIXError(.EINVAL) }
            native.startHistory = true
            let deadline = ContinuousClock.now + .seconds(5)
            while native.historyPending {
                guard ContinuousClock.now < deadline, view.remote === native else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(1))
            }
            let mounted = replica.state.panes.compactMap { coordinator.resolve($0.identity)?.surfaceViewIfLoaded }
                .filter { $0.remote != nil && $0.window?.isVisible == true }
            guard view === live, mounted.count == 1, let grid = view.viewportGridSize(),
                  let text = view.readText(startRow: 0, startCol: 0, endRow: Int(UInt32.max),
                                           endCol: grid.cols - 1, pointTag: GHOSTTY_POINT_SCREEN)
            else { throw POSIXError(.EINVAL) }
            let rows = text.split(separator: "\n").filter { $0.hasPrefix("row-") }
            var usage = rusage()
            guard rows.count == 10_024, rows.enumerated().allSatisfy({ i, row in
                row == line(i + 1)
            }), getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
            var report = ["pane": pane.id, "frame_ns": Int(frame), "input_ns": Int(latency),
                          "transfer_ns": Int(native.transferTime), "initialize_ns": Int(native.initializeTime),
                          "history_ns": Int(native.historyTime), "ready": progressive ? 1 : 0,
                          "rows": rows.count, "max_rss": usage.ru_maxrss]
            if others.isEmpty && !progressive {
                let begin = DispatchTime.now().uptimeNanoseconds
                view.insertText("burst\n", replacementRange: NSRange(location: NSNotFound, length: 0))
                let completed = try await waitForView(coordinator, pane: pane, marker: "burst-complete")
                guard completed === view, completed.remote === native else { throw POSIXError(.EPIPE) }
                report["burst_ns"] = Int(DispatchTime.now().uptimeNanoseconds - begin)
            }
            FileHandle.standardOutput.write(try JSONEncoder().encode(report) + [10])
            if others.isEmpty && !progressive {
                for rate in [4, 16] {
                    let marker = "load-\(rate)-complete"
                    let completed = try await waitForView(coordinator, pane: pane, marker: marker,
                                                          timeout: .seconds(9), interval: .milliseconds(20))
                    guard completed === view, completed.remote === native else { throw POSIXError(.EPIPE) }
                    FileHandle.standardOutput.write(Data("\(marker)\n".utf8))
                }
            }
        }
    }

    private static func waitForView(_ coordinator: WindowCoordinator, pane: PaneIdentity,
                                    marker: String, timeout: Duration = .seconds(5),
                                    interval: Duration = .milliseconds(1)) async throws -> TerminalSurfaceView {
        let end = ContinuousClock.now + timeout
        while ContinuousClock.now < end {
            if let view = coordinator.resolve(pane)?.surfaceViewIfLoaded, view.remote != nil,
               view.acceptsKeyboardInput, view.window?.isVisible == true, view.layer?.contents != nil,
               let grid = view.viewportGridSize(),
               let viewport = view.readText(startRow: 0, startCol: 0, endRow: grid.rows - 1, endCol: grid.cols - 1),
               viewport.contains(marker) {
                if marker == line(10_024) {
                    let rows = viewport.split(separator: "\n")
                    guard rows.count == grid.rows, rows.enumerated().allSatisfy({ i, row in
                        row == line(10_025 - grid.rows + i)
                    }) else { throw POSIXError(.EINVAL) }
                }
                return view
            }
            try await Task.sleep(for: interval)
        }
        throw POSIXError(.ETIMEDOUT)
    }
}
#endif
