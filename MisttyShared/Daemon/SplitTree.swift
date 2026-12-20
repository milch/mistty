import Foundation

package enum SplitDirection: String, Codable, Sendable {
  case horizontal, vertical

  package var toggled: SplitDirection {
    switch self {
    case .horizontal: return .vertical
    case .vertical: return .horizontal
    }
  }
}

package enum NavigationDirection: String, Codable, Sendable {
  case left, right, up, down
}

package indirect enum PaneLayoutNode: Codable, Equatable, Sendable {
  case leaf(Int)
  case empty
  case split(SplitDirection, PaneLayoutNode, PaneLayoutNode, CGFloat)
}

package struct SplitTree: Codable, Equatable, Sendable {
  package private(set) var root: PaneLayoutNode

  package init(root: PaneLayoutNode) {
    self.root = root
  }

  package struct Bounds {
    package let x, y, width, height: CGFloat
    var minX: CGFloat { x }
    var minY: CGFloat { y }
    var maxX: CGFloat { x + width }
    var maxY: CGFloat { y + height }
    var midX: CGFloat { x + width / 2 }
    var midY: CGFloat { y + height / 2 }

    func split(_ direction: SplitDirection, _ ratio: CGFloat) -> (Bounds, Bounds) {
      switch direction {
      case .horizontal:
        let w = width * ratio
        return (
          Bounds(x: x, y: y, width: w, height: height),
          Bounds(x: x + w, y: y, width: width - w, height: height))
      case .vertical:
        let h = height * ratio
        return (
          Bounds(x: x, y: y, width: width, height: h),
          Bounds(x: x, y: y + h, width: width, height: height - h))
      }
    }
  }

  package var isEmpty: Bool { root == .empty }

  package var leafIDs: [Int] {
    Self.collectLeafIDs(root)
  }

  private static func collectLeafIDs(_ node: PaneLayoutNode) -> [Int] {
    switch node {
    case .leaf(let id):
      return [id]
    case .empty:
      return []
    case .split(_, let a, let b, _):
      return collectLeafIDs(a) + collectLeafIDs(b)
    }
  }

  @discardableResult
  package mutating func remove(pane: Int) -> Bool {
    guard leafIDs.contains(pane) else { return false }
    root = Self.removeNode(root, target: pane) ?? .empty
    return true
  }

  private static func removeNode(_ node: PaneLayoutNode, target: Int) -> PaneLayoutNode? {
    switch node {
    case .leaf(let id) where id == target:
      return nil  // Remove this leaf
    case .leaf:
      return node  // Not the target, keep it
    case .empty:
      return node
    case .split(let dir, let a, let b, let ratio):
      let newA = removeNode(a, target: target)
      let newB = removeNode(b, target: target)
      switch (newA, newB) {
      case (nil, nil): return nil
      case (nil, let remaining): return remaining
      case (let remaining, nil): return remaining
      case (let left?, let right?):
        if case .empty = left { return right }
        if case .empty = right { return left }
        return .split(dir, left, right, ratio)
      }
    }
  }

  package mutating func split(pane: Int, direction: SplitDirection, newPane: Int) {
    root = Self.insertSplit(root, target: pane, direction: direction, newPaneID: newPane)
  }

  private static func insertSplit(
    _ node: PaneLayoutNode,
    target: Int,
    direction: SplitDirection,
    newPaneID: Int
  ) -> PaneLayoutNode {
    switch node {
    case .leaf(let id) where id == target:
      return .split(direction, .leaf(id), .leaf(newPaneID), 0.5)
    case .leaf:
      return node
    case .empty:
      return node
    case .split(let dir, let a, let b, let ratio):
      return .split(
        dir,
        insertSplit(a, target: target, direction: direction, newPaneID: newPaneID),
        insertSplit(b, target: target, direction: direction, newPaneID: newPaneID),
        ratio
      )
    }
  }

  // MARK: - Rotate

  package mutating func rotateDirection(containing pane: Int) {
    root = Self.rotate(root, target: pane)
  }

  private static func rotate(_ node: PaneLayoutNode, target: Int) -> PaneLayoutNode {
    switch node {
    case .leaf, .empty:
      return node
    case .split(let dir, let a, let b, let ratio):
      let isDirectChild: Bool
      switch (a, b) {
      case (.leaf(let id), _) where id == target: isDirectChild = true
      case (_, .leaf(let id)) where id == target: isDirectChild = true
      default: isDirectChild = false
      }

      if isDirectChild {
        return .split(dir.toggled, a, b, ratio)
      }

      return .split(dir, rotate(a, target: target), rotate(b, target: target), ratio)
    }
  }

  // MARK: - Resize

  package mutating func resizeSplit(
    containing pane: Int, delta: CGFloat, along direction: SplitDirection? = nil
  ) {
    root = Self.adjustRatio(root, target: pane, delta: delta, along: direction)
  }

  /// Resize the split whose divider sits between two specific panes. Used by
  /// drag-to-resize where the divider's identity is unambiguous — we know
  /// exactly which split the user grabbed. Walks the tree to find the
  /// lowest ancestor that puts `aRep` and `bRep` on opposite sides, and
  /// bumps that split's ratio by `delta`.
  package mutating func resizeSplit(
    between aRep: Int, and bRep: Int, delta: CGFloat
  ) {
    root = Self.adjustRatioBetween(root, a: aRep, b: bRep, delta: delta)
  }

  private static func adjustRatioBetween(
    _ node: PaneLayoutNode, a: Int, b: Int, delta: CGFloat
  ) -> PaneLayoutNode {
    switch node {
    case .leaf, .empty:
      return node
    case .split(let dir, let childA, let childB, let ratio):
      let aInA = collectLeafIDs(childA).contains(a)
      let aInB = collectLeafIDs(childB).contains(a)
      let bInA = collectLeafIDs(childA).contains(b)
      let bInB = collectLeafIDs(childB).contains(b)

      if (aInA && bInB) || (aInB && bInA) {
        return .split(dir, childA, childB, max(0.1, min(0.9, ratio + delta)))
      }

      if aInA && bInA {
        return .split(
          dir, adjustRatioBetween(childA, a: a, b: b, delta: delta), childB, ratio)
      }
      if aInB && bInB {
        return .split(
          dir, childA, adjustRatioBetween(childB, a: a, b: b, delta: delta), ratio)
      }
      return node
    }
  }

  package mutating func resizeSplit(
    containing pane: Int,
    cells: Int,
    along direction: SplitDirection,
    cellSize: CGFloat,
    tabSize: CGFloat
  ) {
    guard cells != 0, cellSize > 0, tabSize > 0 else { return }
    guard
      let container = Self.targetSplitContainer(
        root, target: pane, along: direction,
        bounds: Bounds(x: 0, y: 0, width: 1, height: 1))
    else { return }
    let containerPx: CGFloat =
      direction == .horizontal ? container.width * tabSize : container.height * tabSize
    guard containerPx > 0 else { return }
    let delta = CGFloat(cells) * cellSize / containerPx
    root = Self.adjustRatio(root, target: pane, delta: delta, along: direction)
  }

  private static func targetSplitContainer(
    _ node: PaneLayoutNode,
    target: Int,
    along direction: SplitDirection,
    bounds: Bounds
  ) -> Bounds? {
    switch node {
    case .leaf, .empty:
      return nil
    case .split(let dir, let a, let b, let ratio):
      let aContains = collectLeafIDs(a).contains(target)
      let bContains = collectLeafIDs(b).contains(target)
      guard aContains || bContains else { return nil }
      if dir == direction {
        return bounds
      }
      let (aBounds, bBounds) = bounds.split(dir, ratio)
      if aContains {
        return targetSplitContainer(a, target: target, along: direction, bounds: aBounds)
      } else {
        return targetSplitContainer(b, target: target, along: direction, bounds: bBounds)
      }
    }
  }

  private static func adjustRatio(
    _ node: PaneLayoutNode,
    target: Int,
    delta: CGFloat,
    along direction: SplitDirection?
  ) -> PaneLayoutNode {
    switch node {
    case .leaf, .empty:
      return node
    case .split(let dir, let a, let b, let ratio):
      let aContains = collectLeafIDs(a).contains(target)
      let bContains = collectLeafIDs(b).contains(target)
      guard aContains || bContains else { return node }

      if direction == nil || direction == dir {
        return .split(dir, a, b, max(0.1, min(0.9, ratio + delta)))
      }

      if aContains {
        return .split(dir, adjustRatio(a, target: target, delta: delta, along: direction), b, ratio)
      } else {
        return .split(dir, a, adjustRatio(b, target: target, delta: delta, along: direction), ratio)
      }
    }
  }

  // MARK: - Pane Navigation

  /// Unit rect of the given pane within the layout (coordinates in [0, 1]).
  package func unitRect(of pane: Int) -> Bounds? {
    Self.collectRects(root, in: Bounds(x: 0, y: 0, width: 1, height: 1))[pane]
  }

  /// ID of the nearest adjacent pane in `direction` using the actual layout
  /// geometry.
  package func adjacentPaneID(from pane: Int, direction: NavigationDirection) -> Int? {
    let rects = Self.collectRects(root, in: Bounds(x: 0, y: 0, width: 1, height: 1))
    guard let source = rects[pane] else { return nil }

    let eps: CGFloat = 1e-4
    var best: (id: Int, movement: CGFloat, orthogonal: CGFloat)?
    for leafID in leafIDs where leafID != pane {
      guard let r = rects[leafID] else { continue }
      let movement: CGFloat
      let orthogonal: CGFloat
      switch direction {
      case .left:
        guard r.maxX <= source.minX + eps else { continue }
        movement = source.minX - r.maxX
        orthogonal = abs(r.midY - source.midY)
      case .right:
        guard r.minX >= source.maxX - eps else { continue }
        movement = r.minX - source.maxX
        orthogonal = abs(r.midY - source.midY)
      case .up:
        guard r.maxY <= source.minY + eps else { continue }
        movement = source.minY - r.maxY
        orthogonal = abs(r.midX - source.midX)
      case .down:
        guard r.minY >= source.maxY - eps else { continue }
        movement = r.minY - source.maxY
        orthogonal = abs(r.midX - source.midX)
      }
      if let current = best {
        if movement < current.movement
          || (abs(movement - current.movement) < eps && orthogonal < current.orthogonal)
        {
          best = (leafID, movement, orthogonal)
        }
      } else {
        best = (leafID, movement, orthogonal)
      }
    }
    return best?.id
  }

  private static func collectRects(_ node: PaneLayoutNode, in bounds: Bounds) -> [Int: Bounds] {
    switch node {
    case .leaf(let id):
      return [id: bounds]
    case .empty:
      return [:]
    case .split(let dir, let a, let b, let ratio):
      let (aBounds, bBounds) = bounds.split(dir, ratio)
      var result = collectRects(a, in: aBounds)
      for (k, v) in collectRects(b, in: bBounds) { result[k] = v }
      return result
    }
  }

  // MARK: - Swap Panes

  /// Swap `pane` with its neighbour in `direction`. Returns the ID of the
  /// pane that was swapped with, or `nil` if there's no neighbour.
  @discardableResult
  package mutating func swapPane(_ pane: Int, direction: NavigationDirection) -> Int? {
    guard let targetID = adjacentPaneID(from: pane, direction: direction) else { return nil }
    root = Self.swapLeafIDs(root, idA: pane, idB: targetID)
    return targetID
  }

  private static func swapLeafIDs(_ node: PaneLayoutNode, idA: Int, idB: Int) -> PaneLayoutNode {
    switch node {
    case .leaf(let id):
      if id == idA { return .leaf(idB) }
      if id == idB { return .leaf(idA) }
      return node
    case .empty:
      return node
    case .split(let dir, let a, let b, let ratio):
      return .split(
        dir, swapLeafIDs(a, idA: idA, idB: idB), swapLeafIDs(b, idA: idA, idB: idB), ratio)
    }
  }
}

package enum StandardLayout: String, Codable, Sendable {
  case evenHorizontal, evenVertical, mainHorizontal, mainVertical, tiled
}

extension SplitTree {
  package static func apply(_ layout: StandardLayout, to panes: [Int]) -> PaneLayoutNode {
    guard !panes.isEmpty else { return .empty }
    guard panes.count > 1 else { return .leaf(panes[0]) }

    switch layout {
    case .evenHorizontal: return evenSplit(.horizontal, panes)
    case .evenVertical: return evenSplit(.vertical, panes)
    case .mainHorizontal: return mainSplit(.horizontal, panes)
    case .mainVertical: return mainSplit(.vertical, panes)
    case .tiled: return tiled(panes)
    }
  }

  // MARK: - Even split

  /// Left-leaning chain of splits. Each level gives 1/N of the space to the left child.
  private static func evenSplit(_ direction: SplitDirection, _ panes: [Int])
    -> PaneLayoutNode
  {
    assert(panes.count >= 2)
    if panes.count == 2 {
      return .split(direction, .leaf(panes[0]), .leaf(panes[1]), 0.5)
    }
    let ratio = 1.0 / Double(panes.count)
    let rest = Array(panes.dropFirst())
    return .split(direction, .leaf(panes[0]), evenSplit(direction, rest), ratio)
  }

  // MARK: - Main split

  /// First pane gets 66% along the primary direction, rest are evenly split along the other.
  private static func mainSplit(_ direction: SplitDirection, _ panes: [Int])
    -> PaneLayoutNode
  {
    assert(panes.count >= 2)
    let main = panes[0]
    let rest = Array(panes.dropFirst())
    let secondaryDirection = direction.toggled
    let restNode: PaneLayoutNode
    if rest.count == 1 {
      restNode = .leaf(rest[0])
    } else {
      restNode = evenSplit(secondaryDirection, rest)
    }
    return .split(direction, .leaf(main), restNode, 0.66)
  }

  // MARK: - Tiled

  /// Grid layout: cols = ceil(sqrt(N)), rows = ceil(N/cols).
  /// Each row is an even horizontal split. Rows are combined with even vertical splits.
  /// Last row is padded with .empty to match column count.
  private static func tiled(_ panes: [Int]) -> PaneLayoutNode {
    assert(panes.count >= 2)
    let cols = Int(ceil(sqrt(Double(panes.count))))
    let rows = Int(ceil(Double(panes.count) / Double(cols)))

    var rowNodes: [PaneLayoutNode] = []
    for row in 0..<rows {
      let start = row * cols
      let end = min(start + cols, panes.count)
      let rowPanes = Array(panes[start..<end])
      let emptyCount = cols - rowPanes.count
      rowNodes.append(buildRow(rowPanes, emptyCount: emptyCount))
    }

    return evenSplitNodes(.vertical, rowNodes)
  }

  /// Build a single row: even horizontal split of panes, padded with .empty nodes.
  private static func buildRow(_ panes: [Int], emptyCount: Int) -> PaneLayoutNode {
    var nodes: [PaneLayoutNode] = panes.map { .leaf($0) }
    nodes.append(contentsOf: Array(repeating: PaneLayoutNode.empty, count: emptyCount))
    return evenSplitNodes(.horizontal, nodes)
  }

  /// Even split of arbitrary PaneLayoutNodes (not just panes).
  private static func evenSplitNodes(_ direction: SplitDirection, _ nodes: [PaneLayoutNode])
    -> PaneLayoutNode
  {
    assert(!nodes.isEmpty)
    if nodes.count == 1 { return nodes[0] }
    if nodes.count == 2 {
      return .split(direction, nodes[0], nodes[1], 0.5)
    }
    let ratio = 1.0 / Double(nodes.count)
    let rest = Array(nodes.dropFirst())
    return .split(direction, nodes[0], evenSplitNodes(direction, rest), ratio)
  }
}
