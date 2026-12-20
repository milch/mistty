import MisttyShared

typealias StandardLayout = MisttyShared.StandardLayout

@MainActor
struct LayoutEngine {
  static func apply(_ layout: StandardLayout, to panes: [MisttyPane]) -> PaneLayoutNode {
    SplitTree.apply(layout, to: panes.map(\.id))
  }
}
