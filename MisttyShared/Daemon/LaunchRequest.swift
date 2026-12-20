import Foundation

package struct LaunchRequest: Sendable {
    package enum InputMode: Sendable {
        case command, shell, exec

        package func initialInput(_ command: String?) -> String? {
            guard let command else { return nil }
            switch self {
            case .command: return nil
            case .shell: return "\(command)\n"
            case .exec: return "exec \(command)\n"
            }
        }
    }

    package let pane: PaneIdentity
    package let directory: URL
    package let command: String?
    package let mode: InputMode
    package let waitAfterCommand: Bool
    package let bundleURL: URL
    package let lastSize: GridSize?

    package init(pane: PaneIdentity, directory: URL, command: String? = nil,
                 mode: InputMode = .command, waitAfterCommand: Bool = false,
                 bundleURL: URL, lastSize: GridSize? = nil) {
        self.pane = pane
        self.directory = directory
        self.command = command
        self.mode = mode
        self.waitAfterCommand = waitAfterCommand
        self.bundleURL = bundleURL
        self.lastSize = lastSize
    }
}
