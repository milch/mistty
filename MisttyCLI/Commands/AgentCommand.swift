import ArgumentParser
import Darwin
import Foundation
import MisttyShared

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        shouldDisplay: false,
        subcommands: [Register.self, Hook.self, CodexArgs.self]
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

    struct CodexArgs: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "codex-args", shouldDisplay: false)

        @Argument(parsing: .captureForPassthrough)
        var argv: [String] = []

        func run() throws {
            guard argv.first == "--" else { throw ExitCode.failure }
            let args = CodexHookArguments.make(argv: Array(argv.dropFirst()))
            let output = Data(args.flatMap { $0.utf8 + [0] })
            try FileHandle.standardOutput.write(contentsOf: output)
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
            if agent == "codex" {
                guard let launchPID = environment["MISTTY_WRAPPER_PID"].flatMap(pid_t.init),
                      Self.hasAncestor(launchPID) else { return }
            }

            let timeout = DispatchWorkItem { _exit(EXIT_SUCCESS) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1), execute: timeout)
            defer { timeout.cancel() }

            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard let event = try? AgentHook.event(agent: agent, input: input),
                  let sessionID = event.sessionID, !sessionID.isEmpty else {
                AgentTrace.log(paneId, "hook ignored (nested, unknown, or invalid)")
                return
            }
            AgentTrace.log(paneId, "agent=\(agent) hook=\(event.name) question=\(event.isQuestion)")

            var params: [String: Any] = [
                "paneId": paneId, "instance": instance.uuidString,
                "generation": generation.uuidString, "sessionID": sessionID,
            ]
            if event.name == "SessionStart" || (agent == "claude" && event.name == "SessionEnd") {
                params["hook"] = event.name
            }
            let method: String
            switch event.action {
            case .status(let status):
                method = "reportAgent"
                params["status"] = status.rawValue
            case .end:
                method = "endAgent"
            }
            do {
                _ = try IPCClient().call(method, params)
            } catch {
                AgentTrace.log(paneId, "hook delivery failed method=\(method)")
            }
        }

        private static func hasAncestor(_ launchPID: pid_t) -> Bool {
            guard launchPID > 1 else { return false }
            var pid = getppid()
            while pid > 1 {
                if pid == launchPID { return true }
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                      let parent = pid_t(exactly: info.pbi_ppid), parent != pid else { return false }
                pid = parent
            }
            return false
        }
    }
}
