import SwiftUI

struct TerminalSurfaceRepresentable: NSViewRepresentable {
  let pane: MisttyPane
  var isActive: Bool = false
  var onSelect: (() -> Void)?

  func makeNSView(context: Context) -> TerminalSurfaceView {
    let view = pane.surfaceView
    view.onSelect = onSelect
    view.isActive = isActive
    return view
  }

  func updateNSView(_ nsView: TerminalSurfaceView, context: Context) {
    nsView.onSelect = onSelect
    nsView.isActive = isActive
  }
}

struct PaneSurface: View {
  let pane: MisttyPane
  let isActive: Bool
  var onSelect: (() -> Void)?

  var body: some View {
    TerminalSurfaceRepresentable(pane: pane, isActive: isActive, onSelect: onSelect)
      .id(pane.remoteCursor?.generation ?? pane.identity.instance)
      .overlay {
        if let message = pane.connectionMessage {
          Text(message).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
      }
  }
}
