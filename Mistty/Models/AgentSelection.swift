struct AgentSelection {
  private(set) var viewport: Range<Int>
  private(set) var savedRows: [Int: String] = [:]

  init(rows: Int) {
    viewport = 0..<rows
  }

  mutating func advance(
    before: [String], after: [String], direction: Int, anchor: inout Int
  ) -> Int {
    guard let motion = Self.motion(before: before, after: after, direction: direction) else { return 0 }
    let (region, shift) = motion
    if viewport.contains(anchor) {
      anchor = min(max(anchor, region.lowerBound), region.upperBound - 1)
    }
    viewport = region
    for row in region where !region.contains(row - shift) {
      savedRows[row - anchor] = before[row]
    }
    anchor -= shift
    return shift
  }

  private static func motion(
    before: [String], after: [String], direction: Int
  ) -> (Range<Int>, Int)? {
    guard before.count == after.count, before.count > 1 else { return nil }
    var bestScore = (0, 0)
    var best: (Range<Int>, Int)?
    for distance in 1..<before.count {
      var moved = 0
      var start = 0
      for row in 0..<(before.count - distance) {
        let old = direction > 0 ? row + distance : row
        let new = direction > 0 ? row : row + distance
        guard before[old] == after[new] else {
          start = row + 1
          moved = 0
          continue
        }
        if before[old] != after[old], !before[old].allSatisfy(\.isWhitespace) {
          moved += 1
        }
        let score = (moved, row - start + 1)
        if moved > 0, score > bestScore {
          bestScore = score
          best = (start..<(row + distance + 1), direction * distance)
        }
      }
    }
    return best
  }
}
