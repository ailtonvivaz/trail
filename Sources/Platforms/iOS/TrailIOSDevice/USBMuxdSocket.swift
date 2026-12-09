import Darwin
import Foundation
import Synchronization
import TrailRuntime

/// A blocking connection to usbmuxd's unix socket. `close()` is safe from any thread and unblocks
/// a read in progress, which is how a cancelled `Listen` stream ends its reader thread.
final class USBMuxdSocket: Sendable {
    private let descriptor: Int32
    private let isClosed = Mutex(false)

    init(path: String, receiveTimeoutSeconds: Int? = nil) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            throw Self.unavailable("The usbmuxd socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw Self.unavailable("The usbmuxd socket could not be created (errno \(errno)).")
        }
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if let receiveTimeoutSeconds {
            var timeout = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw Self.unavailable("usbmuxd is not reachable (errno \(code)).")
        }
        self.descriptor = descriptor
    }

    deinit {
        close()
    }

    func send(_ data: Data) throws {
        var offset = 0
        try data.withUnsafeBytes { buffer in
            while offset < buffer.count {
                let written = Darwin.send(descriptor, buffer.baseAddress! + offset, buffer.count - offset, 0)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else {
                    throw Self.unavailable("The usbmuxd connection closed while writing.")
                }
                offset += written
            }
        }
    }

    func receive(count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { buffer in
            while offset < count {
                let read = Darwin.recv(descriptor, buffer.baseAddress! + offset, count - offset, 0)
                if read < 0, errno == EINTR { continue }
                guard read > 0 else {
                    throw Self.unavailable(
                        read == 0 ? "usbmuxd closed the connection." : "Reading from usbmuxd failed (errno \(errno))."
                    )
                }
                offset += read
            }
        }
        return data
    }

    func close() {
        let first = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
    }

    private static func unavailable(_ message: String) -> TrailError {
        TrailError(code: .hostTransportUnavailable, message: message)
    }
}
