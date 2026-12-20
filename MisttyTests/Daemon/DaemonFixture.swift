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
        return try run(request, as: Response.self)
    }

    static func streamProbe() throws -> PaneStreamTests.Report {
        try run(Data(#"{"chunks":[],"stream":true}"#.utf8), as: PaneStreamTests.Report.self)
    }

    static func workspaceProbe() throws -> [String: Bool] {
        try run(Data(#"{"chunks":[],"workspace":true}"#.utf8), as: [String: Bool].self)
    }

    static func registryProbe() throws -> PaneRegistryTests.Report {
        try run(Data(#"{"chunks":[],"registry":true}"#.utf8), as: PaneRegistryTests.Report.self)
    }

    static func ptyProbe() throws -> PTYJobTests.Report {
        try run(Data(#"{"chunks":[],"pty":true}"#.utf8), as: PTYJobTests.Report.self)
    }

    static func run<T: Decodable>(_ request: Data, as type: T.Type) throws -> T {
        let data = try probeBytes(request)
        guard data.last == 10 else { throw Failure.missingFrame }
        return try JSONDecoder().decode(type, from: data)
    }

    static func probeBytes(_ request: Data) throws -> Data {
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
        guard let data = try response.get() else { throw Failure.missingFrame }
        return data
    }
}

extension DaemonFixture {
    static func isolate(_ process: Process, root: String) {
        process.currentDirectoryURL = URL(filePath: root, directoryHint: .isDirectory)
        process.environment = ["HOME": root, "CFFIXED_USER_HOME": root, "TMPDIR": root, "XDG_STATE_HOME": root,
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "MISTTY_FIXTURE_ROOT": root]
    }

    static func server(root: String) throws -> Process {
        let process = Process()
        process.executableURL = Bundle(for: DaemonFixture.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("misttyd")
        isolate(process, root: root)
        process.arguments = ["--serve-fixture", root]
        try process.run()
        return process
    }
}
