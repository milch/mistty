import Foundation

public struct PaneResponse: Codable, Sendable, PrintableByFormatter {
    public let id: Int
    public let window: Int
    public let directory: String?

    public let epoch: UUID?
    public let instance: UUID?
    public let agent: String?
    public let status: AgentStatus?
    public let unread: Bool?
    public let needsAttention: Bool?
    public let notificationTitle: String?
    public let notificationBody: String?

    public init(
        id: Int, window: Int, directory: String?,
        epoch: UUID? = nil, instance: UUID? = nil,
        agent: String? = nil, status: AgentStatus? = nil,
        unread: Bool? = nil, needsAttention: Bool? = nil,
        notificationTitle: String? = nil, notificationBody: String? = nil
    ) {
        self.id = id
        self.window = window
        self.directory = directory
        self.epoch = epoch
        self.instance = instance
        self.agent = agent
        self.status = status
        self.unread = unread
        self.needsAttention = needsAttention
        self.notificationTitle = notificationTitle
        self.notificationBody = notificationBody
    }

    public static func formatHeader() -> [String] {
        ["ID", "Window", "Directory", "Agent", "Status", "Unread", "Needs Attention", "Notification", "Body"]
    }

    public func formatRow() -> [String] {
        [
            "\(self.id)",
            "\(self.window)",
            self.directory ?? "-",
            self.agent ?? "-",
            self.status?.rawValue ?? "-",
            self.unread.map { $0 ? "yes" : "no" } ?? "-",
            self.needsAttention.map { $0 ? "yes" : "no" } ?? "-",
            self.notificationTitle ?? "-",
            self.notificationBody ?? "-",
        ]
    }
}
