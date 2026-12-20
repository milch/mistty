import Foundation

public struct PaneIdentity: Hashable, Sendable, Codable {
  public let id: Int
  public let instance: UUID

  public init(id: Int, instance: UUID = UUID()) {
    self.id = id
    self.instance = instance
  }
}
