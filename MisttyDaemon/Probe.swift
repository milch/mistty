#if DEBUG
import Foundation
import MisttyDaemonCore
import MisttyShared

enum Probe {
    private struct Request: Decodable {
        let chunks: [Data]
        let limit: Int?
    }

    private struct Response: Encodable {
        var text = ""
        var titleEvents: [String] = []
        var replies: [String] = []
        var deferred: [Bool] = []
    }

    static func run() throws {
        guard let frame = readLine() else { throw CocoaError(.fileReadCorruptFile) }
        let request = try JSONDecoder().decode(Request.self, from: Data(frame.utf8))
        let limit = request.limit ?? HeadlessTerminal.maximumContinuation
        let initial = GridSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
        var terminal = try HeadlessTerminal(size: initial, limit: limit)
        var response = Response()
        for (index, chunk) in request.chunks.enumerated() {
            terminal.feed(chunk)
            response.titleEvents += terminal.drainTitles()
            response.replies += terminal.drainReplies().map { String(decoding: $0, as: UTF8.self) }
            if index + 1 < request.chunks.count {
                do {
                    terminal = try HeadlessTerminal(snapshot: terminal.snapshot(), limit: limit)
                    response.deferred.append(false)
                    try terminal.resize(index.isMultiple(of: 2)
                        ? GridSize(columns: 90, rows: 30, pixelWidth: 900, pixelHeight: 600)
                        : initial)
                } catch HeadlessTerminal.Failure.continuationUnavailable {
                    response.deferred.append(true)
                }
            }
        }
        response.text = try terminal.text()
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(response) + [10])
    }
}
#endif
