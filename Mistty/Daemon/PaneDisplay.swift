import AppKit
import MisttyShared

@MainActor
final class PaneDisplay: RemoteSurfaceSink {
  #if MISTTY_PROFILE
  static let progressive = ProcessInfo.processInfo.environment["MISTTY_HISTORY"] == "ready"
  private var transferStart: UInt64 = 0
  #else
  static let progressive = false
  #endif

  private let pane: MisttyPane
  private weak var store: WindowsStore?
  private var historyTask: Task<Void, Never>?
  private var pending: TerminalSurfaceView?
  private var cursor: PaneCursor?

  init(pane: MisttyPane, store: WindowsStore) {
    self.pane = pane
    self.store = store
  }

  struct Retry {
    private var delay = Duration.milliseconds(100)

    mutating func next(after elapsed: Duration) -> Duration {
      if elapsed > .seconds(10) { delay = .milliseconds(100) }
      defer { delay = min(.seconds(5), delay * 2) }
      return delay
    }
  }

  func subscribe(client: DaemonClient, attachment: UUID) -> () -> Void {
    let remote = RemoteSurface(sink: self)
    let identity = pane.identity
    let task = Task { [remote] in
      var retry = Retry()
      while !Task.isCancelled {
        let start = ContinuousClock.now
        do {
          let stream = try await client.subscribe(identity, deliver: remote.accept)
          for try await frame in stream {
            try Task.checkCancellation()
            if case .resync(let reason) = frame.kind { throw RemoteSurface.Failure.resync(reason) }
            if case .published = frame.kind {
              #if MISTTY_PROFILE
              transferStart = DispatchTime.now().uptimeNanoseconds
              #endif
              try remote.begin(frame.cursor, attachment: attachment, send: client.send)
              continue
            }
            try remote.accept(frame)
            if case .snapshotEnd = frame.kind {
              try await client.flushReady()
              try Task.checkCancellation()
              try remote.confirmReady(frame.cursor)
              let view = pane.surfaceViewIfLoaded
              if let native = view?.remote, native.historyPending {
                applyHistory(native, cut: frame.cursor, remote: remote, client: client)
              }
              view?.remotePaste = { [weak remote, weak view, cut = frame.cursor] data in
                guard view?.acceptsKeyboardInput == true else { return }
                remote?.paste(data, from: cut)
              }
            }
          }
          throw RemoteSurface.Failure.disconnected
        } catch {
          guard !Task.isCancelled else { return }
          #if MISTTY_PROFILE
          FileHandle.standardOutput.write(Data("rejected pane stream \(error)\n".utf8))
          #endif
          client.unsubscribe(identity)
          remote.disconnect()
          if case RemoteSurface.Failure.policyChanged = error { continue }
          switch error {
          case RemoteSurface.Failure.resync(.snapshotTooLarge):
            pane.connectionMessage = "Terminal snapshot exceeds the transfer limit"
          case RemoteSurface.Failure.resync(.continuationUnavailable):
            pane.connectionMessage = "Waiting for a complete terminal sequence…"
          default:
            pane.connectionMessage = "Reconnecting terminal…"
          }
          try? await Task.sleep(for: retry.next(after: ContinuousClock.now - start))
        }
      }
    }
    return {
      task.cancel()
      client.unsubscribe(identity)
      remote.disconnect()
      self.pane.connectionMessage = nil
    }
  }

  private func applyHistory(_ native: NativeRemoteSurface, cut: PaneCursor,
                            remote: RemoteSurface, client: DaemonClient) {
    historyTask = Task { [weak native, weak self, weak remote] in
      do {
        while native?.historyPending == true {
          try Task.checkCancellation()
          guard self?.cursor == cut else { return }
          #if MISTTY_PROFILE
          if native?.startHistory != true {
            try await Task.sleep(for: .milliseconds(1))
            continue
          }
          #endif
          try native?.advanceHistory()
          await Task.yield()
        }
      } catch {
        guard !Task.isCancelled, self?.cursor == cut else { return }
        remote?.disconnect()
        client.unsubscribe(cut.pane)
      }
    }
  }

  func restore(_ snapshot: SnapshotCut, write: @escaping @MainActor (Data) -> Void,
               geometry: @escaping @MainActor (GridSize) -> Void) -> Bool {
    guard let app = GhosttyAppManager.shared.app, let store,
          let state = store.pane(byId: pane.id)?.window ?? store.popup(byPaneId: pane.id)?.window,
          let window = store.trackedNSWindow(byId: state.id)?.window,
          let bounds = window.contentView?.bounds else { return false }
    cursor = snapshot.cursor
    #if MISTTY_PROFILE
    let transfer = DispatchTime.now().uptimeNanoseconds - transferStart
    #endif
    pending = TerminalSurfaceView(remoteApp: app, frame: bounds, scale: window.backingScaleFactor,
                                  snapshot: snapshot, progressive: Self.progressive,
                                  ui: MisttyConfig.current.ui, write: write, geometry: geometry)
    #if MISTTY_PROFILE
    pending?.remote?.transferTime = transfer
    #endif
    if let surface = pending?.remote?.surface {
      GhosttyAppManager.shared.applyConfig(to: surface)
    }
    return pending != nil
  }

  func mount() {
    guard let pending, let cursor else { return }
    self.pending = nil
    pending.remoteStore = store
    pane.installRemote(pending, cursor: cursor)
    store?.scheduleAttentionReview()
  }

  func discard() {
    historyTask?.cancel()
    historyTask = nil
    pending?.tearDownSurface()
    pending = nil
    if let cursor, pane.remoteCursor == cursor {
      pane.discardRemote()
      store?.reviewFocusedPane()
    }
    cursor = nil
  }

  func pasteTooLarge(limit: Int) {
    guard let window = pane.surfaceViewIfLoaded?.window, window.attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = "Paste too large"
    alert.informativeText = "Daemon mode accepts up to \(limit / 1024) KiB per paste. Try pasting in smaller parts."
    alert.beginSheetModal(for: window)
  }

  func apply(_ frame: PaneFrame) -> Bool {
    guard let native = pane.surfaceViewIfLoaded?.remote else { return false }
    switch frame.kind {
    case .output: return native.feed(frame.bytes)
    case .geometry(let size):
      return native.resize(columns: size.columns, rows: size.rows,
                           pixelWidth: size.pixelWidth, pixelHeight: size.pixelHeight)
    default: return false
    }
  }
}
