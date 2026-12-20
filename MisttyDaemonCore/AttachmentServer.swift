import Darwin
import Foundation
import MisttyShared

public final class AttachmentServer: Sendable {
    public typealias Session = @Sendable (Int32, Welcome) -> Void
    private let owner: SocketOwner
    private let handshake = Handshake()
    private let session: Session
    private let cli: @Sendable (Int32) -> Void

    public init(paths: DaemonPaths, cli: @escaping @Sendable (Int32) -> Void,
                session: @escaping Session) throws {
        owner = try SocketOwner.acquire(paths: paths)
        self.cli = cli
        self.session = session
    }

    public func run() throws -> Never {
        let commands = try owner.listen(gui: false)
        let gui = try owner.listen(gui: true)
        Thread.detachNewThread { [self] in acceptClients(commands, serve: cli) }
        acceptClients(gui, serve: negotiate)
    }

    private func acceptClients(_ listener: SocketOwner.Listener, serve: @escaping @Sendable (Int32) -> Void) -> Never {
        let capacity = DispatchSemaphore(value: 32)
        while true {
            let fd = accept(listener.fileDescriptor, nil, nil)
            if fd < 0 {
                if errno != EINTR { usleep(10_000) }
                continue
            }
            var on: Int32 = 1
            guard UnixSocket.isSameUser(fd: fd), fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  capacity.wait(timeout: .now()) == .success else {
                close(fd)
                continue
            }
            DispatchQueue.global().async {
                defer {
                    close(fd)
                    capacity.signal()
                }
                serve(fd)
            }
        }
    }

    private func negotiate(_ fd: Int32) {
        guard let payload = UnixSocket.receiveFrame(fd: fd, maxSize: Handshake.maxSize, deadline: .now() + 2),
              let hello = try? JSONDecoder().decode(Hello.self, from: payload) else { return }
        let result: Result<Welcome, Handshake.Failure>
        do { result = .success(try handshake.negotiate(hello)) }
        catch { result = .failure(error) }
        defer {
            if case .success(let welcome) = result, let id = welcome.attachment { handshake.revoke(id) }
        }
        guard let response = try? JSONEncoder().encode(Handshake.Reply(result)),
              UnixSocket.sendFrame(fd: fd, payload: response),
              case .success(let welcome) = result, welcome.attachment != nil else { return }
        session(fd, welcome)
    }
}
