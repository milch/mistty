import Foundation
import MisttyShared

typealias PaneLayoutNode = MisttyShared.PaneLayoutNode
typealias PaneLayout = SplitTree

@MainActor
extension PaneLayout {
  init(pane: MisttyPane) {
    self.init(root: .leaf(pane.id))
  }

  @discardableResult
  mutating func remove(pane: MisttyPane) -> Bool {
    remove(pane: pane.id)
  }

  mutating func split(pane: MisttyPane, direction: SplitDirection, newPane: MisttyPane) {
    split(pane: pane.id, direction: direction, newPane: newPane.id)
  }

  mutating func rotateDirection(containing pane: MisttyPane) {
    rotateDirection(containing: pane.id)
  }

  mutating func resizeSplit(
    containing pane: MisttyPane, delta: CGFloat, along direction: SplitDirection? = nil
  ) {
    resizeSplit(containing: pane.id, delta: delta, along: direction)
  }

  mutating func resizeSplit(
    between aRep: MisttyPane, and bRep: MisttyPane, delta: CGFloat
  ) {
    resizeSplit(between: aRep.id, and: bRep.id, delta: delta)
  }

  mutating func resizeSplit(
    containing pane: MisttyPane,
    cells: Int,
    along direction: SplitDirection,
    cellSize: CGFloat,
    tabSize: CGFloat
  ) {
    resizeSplit(containing: pane.id, cells: cells, along: direction, cellSize: cellSize, tabSize: tabSize)
  }

  func unitRect(of pane: MisttyPane) -> CGRect? {
    unitRect(of: pane.id).map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
  }

  func adjacentPaneID(from pane: MisttyPane, direction: NavigationDirection) -> Int? {
    adjacentPaneID(from: pane.id, direction: direction)
  }

  @discardableResult
  mutating func swapPane(_ pane: MisttyPane, direction: NavigationDirection) -> Int? {
    swapPane(pane.id, direction: direction)
  }

  /// Resolves `leafIDs` to `MisttyPane` instances in display order. The
  /// supplied `panes` array is the source of truth (typically
  /// `tab.panes`); leaves whose IDs no longer have a corresponding pane
  /// are silently dropped.
  func leaves(in panes: [MisttyPane]) -> [MisttyPane] {
    let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) })
    return leafIDs.compactMap { byID[$0] }
  }

  func adjacentPane(
    from pane: MisttyPane, direction: NavigationDirection, in panes: [MisttyPane]
  ) -> MisttyPane? {
    guard let id = adjacentPaneID(from: pane, direction: direction) else { return nil }
    return panes.first { $0.id == id }
  }
}
