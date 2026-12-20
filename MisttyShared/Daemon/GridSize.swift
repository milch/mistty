public struct GridSize: Codable, Equatable, Sendable {
    public let columns: UInt16
    public let rows: UInt16
    public let pixelWidth: UInt32
    public let pixelHeight: UInt32

    public init(columns: UInt16, rows: UInt16, pixelWidth: UInt32, pixelHeight: UInt32) {
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}
