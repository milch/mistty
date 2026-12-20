import Darwin
import Foundation
import MisttyShared

package final class CheckpointStore {
    private let owner: SocketOwner
    private var path: String { owner.paths.recovery }
    private var loaded = false
    private var previous: Data?
    private static let maxBytes = 16 * 1024 * 1024

    package init(owner: SocketOwner) {
        self.owner = owner
    }

    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func read() throws -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { throw POSIXError(.EPERM) }
        guard info.st_size > 0, info.st_size <= Self.maxBytes,
              let data = try file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
        else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    package func load() throws -> WorkspaceSnapshot? {
        let data = try read()
        let snapshot = try data.map { try JSONDecoder().decode(WorkspaceSnapshot.self, from: $0) }
        try snapshot?.validate()
        previous = data
        loaded = true
        return snapshot
    }

    package func save(_ snapshot: WorkspaceSnapshot) throws {
        try stage(snapshot).commit()
    }

    final class Staged {
        private let store: CheckpointStore
        private let staging: String
        private let data: Data

        fileprivate init(store: CheckpointStore, staging: String, data: Data) {
            self.store = store
            self.staging = staging
            self.data = data
        }

        deinit { unlink(staging) }

        func commit() throws {
            guard try store.read() == store.previous else { throw POSIXError(.ESTALE) }
            let flags: UInt32 = store.previous == nil ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(staging, store.path, flags) == 0 else { throw CheckpointStore.failure }
            store.previous = data
        }
    }

    func stage(_ snapshot: WorkspaceSnapshot) throws -> Staged {
        if !loaded { _ = try load() }
        try snapshot.validate()
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maxBytes else { throw POSIXError(.EFBIG) }

        let staging = path + "." + UUID().uuidString
        let fd = open(staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.failure }
        let staged = Staged(store: self, staging: staging, data: data)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        return staged
    }
}
