import Foundation

public struct WindowResponse: Codable, Sendable, PrintableByFormatter {
    public let id: Int
    public let sessionCount: Int
    public let attentionCount: Int?

    public init(id: Int, sessionCount: Int, attentionCount: Int? = nil) {
        self.id = id
        self.sessionCount = sessionCount
        self.attentionCount = attentionCount
    }

    public static func formatHeader() -> [String] {
        [
            "ID",
            "Sessions",
            "Attention",
        ]
    }

    public func formatRow() -> [String] {
        [
            "\(self.id)",
            "\(self.sessionCount)",
            attentionCount.map(String.init) ?? "-",
        ]
    }
}
