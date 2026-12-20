import Darwin
import Foundation

public final class SocketOwner: Sendable {
    private let lock: FileHandle
    public let paths: DaemonPaths

    private init(lock: FileHandle, paths: DaemonPaths) {
        self.lock = lock
        self.paths = paths
    }

    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    public static func acquire(paths: DaemonPaths) throws -> SocketOwner {
        let directory = paths.directory
        guard [paths.cli, paths.gui].allSatisfy({ UnixSocket.makeSockaddr(path: $0) != nil }) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw failure }
        let dir = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw failure }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 else { throw POSIXError(.EPERM) }

        let fd = open(paths.lock, O_CREAT | O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure }
        let owner = SocketOwner(lock: FileHandle(fileDescriptor: fd, closeOnDealloc: true), paths: paths)
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600 else {
            throw POSIXError(.EPERM)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw failure }
        try owner.clearStaleEndpoints()
        return owner
    }

    private func clearStaleEndpoints() throws {
        var stale: [(String, stat)] = []
        for path in [paths.cli, paths.gui] {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw Self.failure
            }
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw POSIXError(.EPERM)
            }
            let peer = UnixSocket.connect(path: path, nonBlocking: true)
            if peer >= 0 {
                close(peer)
                throw POSIXError(.EADDRINUSE)
            }
            guard errno == ECONNREFUSED else { throw Self.failure }
            stale.append((path, info))
        }
        for (path, original) in stale {
            var current = stat()
            guard lstat(path, &current) == 0, current.st_dev == original.st_dev,
                  current.st_ino == original.st_ino, current.st_mode == original.st_mode else {
                throw POSIXError(.EADDRINUSE)
            }
            guard unlink(path) == 0 else { throw Self.failure }
        }
    }

    public func listen(gui: Bool) throws -> FileHandle {
        let path = gui ? paths.gui : paths.cli
        guard var addr = UnixSocket.makeSockaddr(path: path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.failure }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 32) == 0 else {
            throw Self.failure
        }
        return handle
    }
}
