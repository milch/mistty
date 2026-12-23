import Darwin
import Foundation
import os
import Security
import ServiceManagement

@objc package protocol DaemonBootstrap {
    func start(_ intent: String, channel: FileHandle, environment: [String: String],
               reply: @escaping (Bool) -> Void)
}

package enum DaemonAgent {
    package static func name(in app: URL) throws -> String {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let id = info?["CFBundleIdentifier"] as? String else { throw Startup.wrongVariant }
        return id + ".misttyd"
    }

    package static func requirement(in app: URL, executables: [String]) throws -> String {
        try executables.map { name in
            let url = app.appendingPathComponent("Contents/MacOS/" + name)
            var code: SecStaticCode?
            var requirement: SecRequirement?
            var text: CFString?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
                  SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
                throw Startup.unavailable
            }
            return "(\(text))"
        }.joined(separator: " or ")
    }

    static func launch(_ intent: StartIntent, channel: Int32, environment: [String: String]) throws {
        guard let app = DaemonMode.bundle else { throw Startup.wrongVariant }
        let name = try name(in: app)
        try register(name, in: app)
        let connection = NSXPCConnection(machServiceName: name)
        connection.setCodeSigningRequirement(try requirement(in: app, executables: ["misttyd"]))
        try launch(intent, channel: channel, environment: environment, connection: connection)
    }

    private static func register(_ name: String, in app: URL) throws {
        let plist = name + ".plist"
        let service = SMAppService.agent(plistName: plist)
        let config = app.appendingPathComponent("Contents/Library/LaunchAgents/" + plist)
        let identity = try requirement(in: app, executables: ["mistty-agent"])
        let stamp = try PropertyListEncoder().encode([Data(app.path.utf8), Data(identity.utf8), Data(contentsOf: config)])
        let paths = DaemonPaths.server
        let marker = URL(filePath: paths.lock + ".agent")

        let owner: SocketOwner
        do { (owner, _) = try SocketOwner.reserve(paths: paths) }
        catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK { throw Startup.racing }
        defer { withExtendedLifetime(owner) {} }
        if service.status == .requiresApproval { throw Startup.approval }
        if service.status == .enabled {
            if (try? Data(contentsOf: marker)) == stamp { return }
            try service.unregister()
        }
        do { try service.register() }
        catch {
            if service.status == .requiresApproval { throw Startup.approval }
            throw error
        }
        if service.status == .requiresApproval { throw Startup.approval }
        guard service.status == .enabled else { throw Startup.unavailable }
        try stamp.write(to: marker, options: .atomic)
    }

    package static func launch(_ intent: StartIntent, channel: Int32, environment: [String: String],
                               connection: NSXPCConnection) throws {
        connection.remoteObjectInterface = NSXPCInterface(with: DaemonBootstrap.self)
        connection.resume()
        defer { connection.invalidate() }
        let done = DispatchSemaphore(value: 0)
        let accepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in done.signal() }
        guard let agent = proxy as? DaemonBootstrap else { throw Startup.invalid }
        agent.start(intent.rawValue, channel: FileHandle(fileDescriptor: channel, closeOnDealloc: false),
                    environment: environment) { success in
            accepted.withLock { $0 = success }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { throw Startup.timedOut }
        guard let success = accepted.withLock({ $0 }) else { throw Startup.unavailable }
        guard success else { throw Startup.racing }
    }
}

package final class DaemonAgentListener: NSObject, NSXPCListenerDelegate, DaemonBootstrap, Sendable {
    private let claimed = OSAllocatedUnfairLock(initialState: false)
    private let run: @Sendable (StartIntent, FileHandle, [String: String]) -> Void

    package init(run: @escaping @Sendable (StartIntent, FileHandle, [String: String]) -> Void) {
        self.run = run
    }

    package func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: DaemonBootstrap.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    package func start(_ intent: String, channel: FileHandle, environment: [String: String],
                       reply: @escaping (Bool) -> Void) {
        guard let intent = StartIntent(rawValue: intent),
              (try? Startup.configure(channel.fileDescriptor)) != nil,
              claimed.withLock({ value in
                  guard !value else { return false }
                  value = true
                  return true
              }) else {
            reply(false)
            return
        }
        reply(true)
        run(intent, channel, environment)
    }
}
