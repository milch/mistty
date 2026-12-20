import Foundation

public struct TabResponse: Codable, Sendable, PrintableByFormatter {
    public let id: Int
    public let window: Int
    public let title: String
    public let paneCount: Int
    public let paneIds: [Int]
    public let attentionCount: Int?

    public init(id: Int, window: Int, title: String, paneCount: Int, paneIds: [Int],
                attentionCount: Int? = nil) {
        self.id = id
        self.window = window
        self.title = title
        self.paneCount = paneCount
        self.paneIds = paneIds
        self.attentionCount = attentionCount
    }

    public static func formatHeader() -> [String] {
        [
            "ID",
            "Window",
            "Title",
            "Panes",
            "Pane IDs",
            "Attention",
        ]
    }

    public func formatRow() -> [String] {
        [
            "\(self.id)",
            "\(self.window)",
            self.title,
            "\(self.paneCount)",
            self.paneIds.map { "\($0)" }.joined(separator: ", "),
            attentionCount.map(String.init) ?? "-",
        ]
    }
}
