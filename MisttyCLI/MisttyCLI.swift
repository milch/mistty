import ArgumentParser
import Foundation
import MisttyShared

@main
struct MisttyCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mistty-cli",
        abstract: "Control Mistty terminal emulator",
        subcommands: [
            DaemonCommand.self,
            SessionCommand.self,
            TabCommand.self,
            PaneCommand.self,
            AgentCommand.self,
            ResumeProgram.self,
            WindowCommand.self,
            PopupCommand.self,
            ConfigCommand.self,
            DebugCommand.self,
            VersionCommand.self,
        ]
    )
}
