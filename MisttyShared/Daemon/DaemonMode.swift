import Foundation
import TOMLKit
import MachO

package enum DaemonMode {
    package static let defaultEnabled = true

    package static var fixtureRoot: String? {
        #if DEBUG || MISTTY_PROFILE
        if let root = ProcessInfo.processInfo.environment["MISTTY_FIXTURE_ROOT"] {
            let prefix = "/private/tmp/mistty-"
            var info = stat()
            guard root.hasPrefix(prefix), UUID(uuidString: String(root.dropFirst(prefix.count))) != nil,
                  lstat(root, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & (S_IFMT | 0o7777) == S_IFDIR | 0o700 else { exit(EX_USAGE) }
            return root
        }
        #endif
        #if MISTTY_PROFILE
        exit(EX_USAGE)
        #else
        return nil
        #endif
    }

    package static var configURL: URL {
        let home = fixtureRoot.map { URL(filePath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".config/mistty/config.toml")
    }

    package static func enabled(_ table: TOMLTable) -> Bool {
        guard let value = table["daemon"] else { return defaultEnabled }
        guard let settings = value.table else { return false }
        guard let enabled = settings["enabled"] else { return defaultEnabled }
        return enabled.bool ?? false
    }

    package static var enabled: Bool {
        do {
            let contents = try String(contentsOf: configURL, encoding: .utf8)
            return try enabled(TOMLTable(string: contents))
        } catch CocoaError.fileReadNoSuchFile {
            return defaultEnabled
        } catch {
            return false
        }
    }

    package static var executable: URL {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { exit(EX_SOFTWARE) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil).resolvingSymlinksInPath()
    }

    package static var bundle: URL? {
        let bin = executable.deletingLastPathComponent()
        let app = bin.deletingLastPathComponent().deletingLastPathComponent()
        return bin.lastPathComponent == "MacOS" && app.pathExtension == "app" ? app : nil
    }
}
