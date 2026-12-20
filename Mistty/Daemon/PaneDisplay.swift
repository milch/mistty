import AppKit
import MisttyShared

@MainActor
final class PaneDisplay: RemoteSurfaceSink {
  private let pane: MisttyPane
  private weak var store: WindowsStore?
  private var pending: TerminalSurfaceView?
  private var cursor: PaneCursor?

  init(pane: MisttyPane, store: WindowsStore) {
    self.pane = pane
    self.store = store
  }

  func subscribe(client: DaemonClient, attachment: UUID) -> () -> Void {
    let remote = RemoteSurface(sink: self)
    let identity = pane.identity
    let task = Task { [remote] in
      var delay = Duration.milliseconds(100)
      while !Task.isCancelled {
        let start = ContinuousClock.now
        do {
          let stream = try await client.subscribe(identity)
          for try await frame in stream {
            try Task.checkCancellation()
            if case .resync(let reason) = frame.kind { throw RemoteSurface.Failure.resync(reason) }
            if case .published = frame.kind {
              try remote.begin(frame.cursor, attachment: attachment, send: client.send)
              continue
            }
            try remote.accept(frame)
            if case .snapshotEnd = frame.kind {
              try await client.flushReady()
              try Task.checkCancellation()
              try remote.confirmReady(frame.cursor)
              let view = pane.surfaceViewIfLoaded
              view?.remotePaste = { [weak remote, weak view, cut = frame.cursor] data in
                guard view?.acceptsKeyboardInput == true else { return }
                remote?.paste(data, from: cut)
              }
            }
          }
          throw RemoteSurface.Failure.disconnected
        } catch {
          guard !Task.isCancelled else { return }
          client.unsubscribe(identity)
          remote.disconnect()
          switch error {
          case RemoteSurface.Failure.resync(.snapshotTooLarge):
            pane.connectionMessage = "Terminal snapshot exceeds the transfer limit"
          case RemoteSurface.Failure.resync(.continuationUnavailable):
            pane.connectionMessage = "Waiting for a complete terminal sequence…"
          default:
            pane.connectionMessage = "Reconnecting terminal…"
          }
          if ContinuousClock.now - start > .seconds(10) { delay = .milliseconds(100) }
          try? await Task.sleep(for: delay)
          delay = min(.seconds(5), delay * 2)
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

  func restore(_ snapshot: SnapshotCut, write: @escaping @MainActor (Data) -> Void,
               geometry: @escaping @MainActor (GridSize) -> Void) -> Bool {
    guard let app = GhosttyAppManager.shared.app, let store,
          let state = store.pane(byId: pane.id)?.window ?? store.popup(byPaneId: pane.id)?.window,
          let window = store.trackedNSWindow(byId: state.id)?.window,
          let bounds = window.contentView?.bounds else { return false }
    cursor = snapshot.cursor
    pending = TerminalSurfaceView(remoteApp: app, frame: bounds, scale: window.backingScaleFactor,
                                  snapshot: snapshot, ui: MisttyConfig.current.ui, write: write, geometry: geometry)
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
    pending?.tearDownSurface()
    pending = nil
    if let cursor, pane.remoteCursor == cursor {
      pane.discardRemote()
      store?.reviewFocusedPane()
    }
    cursor = nil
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
