import Foundation

public struct PaneIdentity: Equatable, Sendable {
  public let id: Int
  public let instance: UUID

  public init(id: Int, instance: UUID) {
    self.id = id
    self.instance = instance
  }
}
