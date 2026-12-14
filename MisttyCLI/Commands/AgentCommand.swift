import ArgumentParser
import Darwin
import Foundation
import MisttyShared

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        shouldDisplay: false,
        subcommands: [Register.self, Hook.self]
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

    struct Hook: ParsableCommand {
        @Argument var agent: String

        func run() {
            let environment = ProcessInfo.processInfo.environment
            guard let socket = environment[MisttyIPC.socketPathEnvVar], !socket.isEmpty,
                  let paneId = environment["MISTTY_PANE_ID"].flatMap(Int.init), paneId > 0,
                  let instance = environment["MISTTY_PANE_INSTANCE"].flatMap(UUID.init(uuidString:)),
                  let generation = environment["MISTTY_AGENT_GENERATION"].flatMap(UUID.init(uuidString:))
            else { return }

            let timeout = DispatchWorkItem { _exit(EXIT_SUCCESS) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1), execute: timeout)
            defer { timeout.cancel() }

            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard let event = try? AgentHook.event(agent: agent, input: input),
                  let sessionID = event.sessionID, !sessionID.isEmpty else { return }

            var params: [String: Any] = [
                "paneId": paneId, "instance": instance.uuidString,
                "generation": generation.uuidString, "sessionID": sessionID,
            ]
            let method: String
            switch event.action {
            case .status(let status):
                method = "reportAgent"
                params["status"] = status.rawValue
            case .end:
                method = "endAgent"
            }
            _ = try? IPCClient().call(method, params)
        }
    }
}
