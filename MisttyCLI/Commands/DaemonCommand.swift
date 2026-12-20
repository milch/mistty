import ArgumentParser
import Foundation
import MisttyShared

struct DaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon", abstract: "Manage the headless workspace",
        subcommands: [Start.self, Status.self, Stop.self])

    struct Start: AsyncParsableCommand {
        @Flag(help: "Restore the saved workspace after daemon loss.") var restore = false
        @Flag(help: "Discard the saved workspace after daemon loss.") var fresh = false

        mutating func validate() throws {
            if restore && fresh { throw ValidationError("Choose either --restore or --fresh.") }
        }

        mutating func run() async throws {
            let launcher = DaemonLauncher()
            let welcome = try await launcher.connectOrStart(restore ? .restore : fresh ? .fresh : .CLI)
            print("Daemon running (epoch \(welcome.epoch))")
        }
    }

    struct Status: ParsableCommand {
        mutating func run() throws {
            let status = try DaemonLauncher().status()
            print("Daemon running (pid \(status.pid), epoch \(status.epoch), \(status.panes) panes)")
        }
    }

    struct Stop: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save the workspace for recovery, close every pane and quit the attached app.")
        @Flag(help: "Confirm termination of every pane.") var yes = false
        @Flag(help: "Discard the workspace instead of offering recovery on next launch.") var discard = false

        mutating func run() throws {
            let launcher = DaemonLauncher()
            let status = try launcher.status()
            guard status.windows == 0 || yes else {
                let action = discard ? "Discard the workspace" : "Save the layout for recovery"
                let flags = discard ? "--yes --discard" : "--yes"
                throw ValidationError("\(action), close \(status.windows) window(s) and end \(status.panes) pane(s). Confirm with daemon stop \(flags).")
            }
            print("Ending \(status.panes) pane(s).")
            try launcher.stop(status, preservingWorkspace: !discard)
            print("Stopped daemon.")
            if !discard && status.windows > 0 {
                print("Reopen Mistty to restore the workspace with new jobs or start fresh.")
            }
        }
    }
}
