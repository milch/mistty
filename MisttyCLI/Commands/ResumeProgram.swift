import ArgumentParser
import Darwin
import Foundation
import MisttyShared

struct ResumeProgram: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume-program", shouldDisplay: false)

    func run() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let socket = environment[MisttyIPC.socketPathEnvVar], !socket.isEmpty,
              let pane = environment["MISTTY_PANE_ID"].flatMap(Int.init),
              let instance = environment["MISTTY_PANE_INSTANCE"] else { throw ExitCode.failure }

        let data = try IPCClient().call("takeProgramResume", ["paneId": pane, "instance": instance])
        let record = try JSONDecoder().decode(ProgramResumeSnapshot.self, from: data)
        guard record.isValid else { throw ExitCode.failure }
        if let directory = record.cwd ?? record.ownerDirectory {
            if chdir(directory) == 0 {
                setenv("PWD", directory, 1)
            } else if record.cwd != nil {
                throw ExitCode.failure
            }
        }

        var argv = record.argv.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard let executable = argv[0], !argv.contains(nil) else { throw ExitCode.failure }
        argv.append(nil)
        execvp(executable, &argv)
        throw ExitCode.failure
    }
}
