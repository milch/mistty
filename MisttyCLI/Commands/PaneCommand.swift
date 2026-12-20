import ArgumentParser
import Foundation
import MisttyShared

struct PaneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pane",
        abstract: "Manage panes",
        subcommands: [
            Create.self,
            List.self,
            Get.self,
            Status.self,
            Close.self,
            Focus.self,
            Resize.self,
            Active.self,
            SendKeys.self,
            RunCommand.self,
            GetText.self,
        ]
    )

    struct Create: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a new pane")

        @Option(name: .long, help: "Tab ID")
        var tab: Int

        @Option(name: .long, help: "Split direction (horizontal or vertical)")
        var direction: String?

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            var params: [String: Any] = ["tabId": tab]
            if let direction { params["direction"] = direction }
            try IPCRun.single("createPane", params, format: format, as: PaneResponse.self)
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List panes in a tab")

        @Option(name: .long, help: "Tab ID")
        var tab: Int

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try IPCRun.list("listPanes", ["tabId": tab], format: format, as: PaneResponse.self)
        }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Get pane details")

        @Argument(help: "Pane ID")
        var id: Int

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try IPCRun.single("getPane", ["id": id], format: format, as: PaneResponse.self)
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Report the pane's agent status")

        @Argument(help: "Status (working, needs-input, done, or idle)")
        var status: AgentStatus

        @Option(name: .long, help: "Pane ID (defaults to MISTTY_PANE_ID)")
        var pane: Int?

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let paneId = pane ?? environment["MISTTY_PANE_ID"].flatMap(Int.init), paneId > 0 else {
                throw ValidationError("Provide a positive --pane ID or run inside a Mistty pane")
            }
            var params: [String: Any] = ["paneId": paneId, "status": status.rawValue]
            if pane == nil {
                guard let instance = environment["MISTTY_PANE_INSTANCE"].flatMap(UUID.init(uuidString:)) else {
                    throw ValidationError("MISTTY_PANE_INSTANCE is missing or invalid")
                }
                params["instance"] = instance.uuidString
            }
            IPCRun.fireAndForget("setPaneStatus", params, format: format,
                                 success: "Pane \(paneId) status set to \(status.rawValue)")
        }
    }

    struct Close: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Close a pane")

        @Argument(help: "Pane ID")
        var id: Int

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            IPCRun.fireAndForget("closePane", ["id": id], format: format,
                                 success: "Pane \(id) closed")
        }
    }

    struct Focus: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Focus a pane")

        @Argument(help: "Pane ID (omit when using --direction)")
        var id: Int?

        @Option(name: .long, help: "Focus direction (left, right, up, down)")
        var direction: String?

        @Option(name: .long, help: "Session ID for direction-based focus (0 = active)")
        var session: Int = 0

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func validate() throws {
            if id == nil && direction == nil {
                throw ValidationError("Provide either a pane ID or --direction")
            }
        }

        func run() throws {
            if let direction {
                try IPCRun.single(
                    "focusPaneByDirection", ["direction": direction, "sessionId": session],
                    format: format, as: PaneResponse.self)
            } else if let id {
                try IPCRun.single("focusPane", ["id": id], format: format, as: PaneResponse.self)
            } else {
                // Should not reach here due to validate()
                OutputFormatter(format: format).printError("Provide either a pane ID or --direction")
                Foundation.exit(1)
            }
        }
    }

    struct Resize: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resize a pane")

        @Argument(help: "Pane ID")
        var id: Int

        @Option(name: .long, help: "Resize direction (up, down, left, right)")
        var direction: String

        @Option(name: .long, help: "Amount to resize")
        var amount: Int = 1

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            IPCRun.fireAndForget(
                "resizePane", ["id": id, "direction": direction, "amount": amount],
                format: format, success: "Pane \(id) resized")
        }
    }

    struct Active: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Get the active pane")

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try IPCRun.single("activePane", format: format, as: PaneResponse.self)
        }
    }

    struct WriteTarget: ParsableArguments {
        @Option(name: .long, help: "Pane ID (0 = active pane)")
        var pane: Int = 0

        @Option(name: .long, help: "Daemon epoch UUID, requires --instance")
        var epoch: String?

        @Option(name: .long, help: "Pane instance UUID, requires --epoch")
        var instance: String?

        func write(_ method: String, key: String, value: String, format: OutputFormat, success: String) throws {
            var params: [String: Any] = ["paneId": pane, key: value]
            var operation = method
            if epoch != nil || instance != nil {
                guard let epoch, UUID(uuidString: epoch) != nil,
                      let instance, UUID(uuidString: instance) != nil else {
                    throw ValidationError("Provide both --epoch and --instance as UUIDs")
                }
                params["epoch"] = epoch
                params["instance"] = instance
                operation = method == "sendKeys" ? "checkedSendKeys" : "checkedRunCommand"
            }
            IPCRun.fireAndForget(operation, params, format: format, success: success)
        }
    }

    struct SendKeys: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "send-keys",
            abstract: "Send keys to a pane"
        )

        @Argument(help: "Keys to send")
        var keys: String

        @OptionGroup var target: WriteTarget

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try target.write("sendKeys", key: "keys", value: keys, format: format, success: "Keys sent")
        }
    }

    struct RunCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run-command",
            abstract: "Run a command in a pane"
        )

        @Argument(help: "Command to run")
        var command: String

        @OptionGroup var target: WriteTarget

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try target.write("runCommand", key: "command", value: command, format: format, success: "Command sent")
        }
    }

    struct GetText: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "get-text",
            abstract: "Get text content from a pane"
        )

        @Option(name: .long, help: "Pane ID (0 = active pane)")
        var pane: Int = 0

        @Option(name: .long, help: "Choose the output format")
        var format: OutputFormat = .auto

        func run() throws {
            try IPCRun.single("getText", ["paneId": pane], format: format,
                              as: GetTextResponse.self, printHeader: false)
        }
    }
}

extension AgentStatus: ExpressibleByArgument {}
