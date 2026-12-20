import CoreFoundation
import Foundation
import os

package struct CLIRequest: Sendable {
    package let method: String
    package let params: [String: any Sendable]
    private let version: Int

    package init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String else { return nil }
        self.method = method
        version = object["v"] as? Int ?? 0
        params = object.mapValues { value -> any Sendable in
            if let string = value as? String { return string }
            if let number = value as? NSNumber { return number }
            return NSNull()
        }
    }

    package func string(_ key: String) -> String? { params[key] as? String }

    package func integer(_ key: String) -> Int? {
        guard let number = params[key] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    package func checkedTarget() throws -> (epoch: UUID, instance: UUID)? {
        guard params["epoch"] != nil || params["instance"] != nil ||
              method == "checkedSendKeys" || method == "checkedRunCommand" else { return nil }
        guard let epoch = string("epoch").flatMap(UUID.init(uuidString:)),
              let instance = string("instance").flatMap(UUID.init(uuidString:)) else {
            throw MisttyIPC.error(.invalidArgument, "Expected both epoch and instance UUIDs")
        }
        return (epoch, instance)
    }

    package static func serve(
        _ fd: Int32, timeoutMessage: String,
        dispatch: (CLIRequest, @escaping @Sendable (Data?, Error?) -> Void) -> Void
    ) {
        let limit = Int(MisttyIPC.maxMessageSize)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              let data = UnixSocket.receiveFrame(fd: fd, maxSize: limit, deadline: .now() + 5) else { return }
        guard let request = Self(data) else {
            UnixSocket.sendFrame(fd: fd, payload: Data([1]) + Data("Invalid request format".utf8))
            return
        }
        let done = DispatchSemaphore(value: 0)
        let response = OSAllocatedUnfairLock(initialState: Data())
        dispatch(request) { data, error in
            let frame: Data
            if let error {
                frame = request.errorFrame(error)
            } else if let data, data.count >= limit {
                frame = request.errorFrame(MisttyIPC.error(.operationFailed, "Response too large"))
            } else {
                frame = Data([0]) + (data ?? Data())
            }
            response.withLock { $0 = frame }
            done.signal()
        }
        let frame = done.wait(timeout: .now() + 10) == .success
            ? response.withLock { $0 }
            : request.errorFrame(MisttyIPC.error(.operationFailed, timeoutMessage))
        UnixSocket.sendFrame(fd: fd, payload: frame)
    }

    private func errorFrame(_ error: Error) -> Data {
        func encode(_ error: Error) -> Data {
            version >= 1 ? MisttyIPC.encodeWireError(error) : Data(error.localizedDescription.utf8)
        }
        let payload = encode(error)
        guard payload.count < Int(MisttyIPC.maxMessageSize) else {
            return Data([1]) + encode(MisttyIPC.error(.operationFailed, "Response too large"))
        }
        return Data([1]) + payload
    }
}
