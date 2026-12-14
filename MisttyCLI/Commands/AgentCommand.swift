import ArgumentParser
import Darwin
import Foundation
import MisttyShared

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        shouldDisplay: false,
        subcommands: [Register.self]
    )

    struct Register: ParsableCommand {
        @Argument var agent: String
        @Argument var pid: pid_t

        private struct Registration: Decodable {
            let generation: UUID
        }

        func run() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let socket = environment[MisttyIPC.socketPathEnvVar], !socket.isEmpty,
                  let paneId = environment["MISTTY_PANE_ID"].flatMap(Int.init), paneId > 0,
                  let instance = environment["MISTTY_PANE_INSTANCE"].flatMap(UUID.init(uuidString:)),
                  pid > 0, agent == "claude" || agent == "codex" else {
                throw ExitCode.failure
            }

            let timeout = DispatchWorkItem { _exit(EXIT_FAILURE) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1), execute: timeout)
            defer { timeout.cancel() }
            let data = try IPCClient().call("registerAgent", [
                "paneId": paneId, "instance": instance.uuidString, "pid": pid, "agent": agent,
            ])
            let registration = try JSONDecoder().decode(Registration.self, from: data)
            timeout.cancel()
            print(registration.generation.uuidString)
        }
    }
}
