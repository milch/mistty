import Darwin
import Foundation
import os

public final class SocketOwner: Sendable {
    private let lock: FileHandle
    private let published = OSAllocatedUnfairLock(initialState: [String: Data]())
    public let paths: DaemonPaths

    private init(lock: FileHandle, paths: DaemonPaths) {
        self.lock = lock
        self.paths = paths
    }

    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    public static func acquire(paths: DaemonPaths) throws -> SocketOwner {
        let (owner, clearStaleEndpoints) = try reserve(paths: paths)
        try clearStaleEndpoints()
        return owner
    }

    package static func reserve(paths: DaemonPaths) throws -> (SocketOwner, () throws -> Void) {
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

        let fd = open(paths.lock, O_CREAT | O_RDWR | O_APPEND | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure }
        let owner = SocketOwner(lock: FileHandle(fileDescriptor: fd, closeOnDealloc: true), paths: paths)
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600 else {
            throw POSIXError(.EPERM)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw failure }
        let stale = try owner.staleEndpoints()
        return (owner, { try owner.clearStaleEndpoints(stale) })
    }

    private func staleEndpoints() throws -> [(String, Data)] {
        let records = try lock.read(upToCount: 1025) ?? Data()
        let managed = records.count <= 1024 ? records.split(separator: 10) : []
        var stale: [(String, Data)] = []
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
            let record = identity(path, info)
            guard managed.contains(record) ||
                (path == paths.cli && info.st_mode & 0o7777 == 0o600 && Self.legacySocketIsClosed(path))
            else { throw POSIXError(.EADDRINUSE) }
            stale.append((path, record))
        }
        return stale
    }

    private static func legacySocketIsClosed(_ path: String) -> Bool {
        guard var addr = UnixSocket.makeSockaddr(path: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        return withUnsafePointer(to: &addr) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == -1 && errno == ECONNREFUSED
            }
        }
    }

    private func clearStaleEndpoints(_ stale: [(String, Data)]) throws {
        for (path, original) in stale {
            var current = stat()
            guard lstat(path, &current) == 0, current.st_uid == geteuid(), current.st_nlink == 1,
                  identity(path, current) == original else {
                throw POSIXError(.EADDRINUSE)
            }
            guard unlink(path) == 0 else { throw Self.failure }
        }
        try lock.truncate(atOffset: 0)
    }

    private func identity(_ path: String, _ info: stat) -> Data {
        let birth = info.st_birthtimespec
        let values = [String(info.st_dev), String(info.st_ino), String(info.st_gen),
                      String(birth.tv_sec), String(birth.tv_nsec), String(info.st_mode)]
        return Data(([path == paths.gui ? "gui" : "cli"] + values).joined(separator: " ").utf8)
    }

    package func withdrawEndpoints() -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(10_000) }
            let complete = published.withLock { records in
                for path in [paths.cli, paths.gui] {
                    guard let record = records[path] else { continue }
                    var info = stat()
                    if lstat(path, &info) != 0 {
                        if errno == ENOENT { records[path] = nil }
                        continue
                    }
                    guard info.st_uid == geteuid(), info.st_nlink == 1, identity(path, info) == record else {
                        records[path] = nil
                        continue
                    }
                    if unlink(path) == 0 || errno == ENOENT { records[path] = nil }
                }
                return records.isEmpty
            }
            if complete { return true }
        }
        return false
    }

    public final class Listener: Sendable {
        private let owner: SocketOwner
        public let fileDescriptor: Int32

        fileprivate init(owner: SocketOwner, fd: Int32) {
            self.owner = owner
            fileDescriptor = fd
        }

        deinit {
            withExtendedLifetime(owner) { _ = Darwin.close(fileDescriptor) }
        }
    }

    public func listen(gui: Bool) throws -> Listener {
        try listen(gui: gui, afterBind: {})
    }

    func listen(gui: Bool, afterBind: () throws -> Void) throws -> Listener {
        let path = gui ? paths.gui : paths.cli
        let staged = paths.directory + "/." + UUID().uuidString.prefix(12)
        guard var addr = UnixSocket.makeSockaddr(path: staged) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure }
        let handle = Listener(owner: self, fd: fd)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.failure }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { throw Self.failure }
        do {
            guard chmod(staged, 0o600) == 0, Darwin.listen(fd, 32) == 0 else { throw Self.failure }
            try afterBind()
            var info = stat()
            guard lstat(staged, &info) == 0 else { throw Self.failure }
            let record = identity(path, info)
            try lock.write(contentsOf: record + [10])
            guard renamex_np(staged, path, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure }
            published.withLock { $0[path] = record }
        } catch {
            unlink(staged)
            throw error
        }
        return handle
    }
}
