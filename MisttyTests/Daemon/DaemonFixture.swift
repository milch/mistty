import Foundation

final class DaemonFixture {
    struct Response: Decodable {
        let text: String
        let titleEvents: [String]
        let replies: [String]
        let deferred: [Bool]
    }

    private struct Request: Encodable {
        let chunks: [Data]
        let limit: Int?
    }

    enum Failure: Error {
        case exit(Int32), timeout, missingFrame
    }

    static func probe(_ chunks: [Data], limit: Int? = nil) throws -> Response {
        let request = try JSONEncoder().encode(Request(chunks: chunks, limit: limit))
        let process = Process()
        process.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("misttyd")
        process.arguments = ["--probe"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        defer {
            for pipe in [input, output] {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.EIO)
        }
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        defer { watchdog.cancel() }
        let response = Result {
            try writer.write(contentsOf: request + [10])
            try writer.close()
            return try output.fileHandleForReading.readToEnd()
        }
        try? writer.close()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL {
            throw Failure.timeout
        }
        guard process.terminationStatus == 0 else { throw Failure.exit(process.terminationStatus) }
        guard let data = try response.get(), data.last == 10 else {
            throw Failure.missingFrame
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }
}
