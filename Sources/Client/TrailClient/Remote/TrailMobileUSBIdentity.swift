#if canImport(Darwin)
import CryptoKit
import Darwin
import Foundation
import TrailLogging

/// A paired Mac can reach the phone's loopback through usbmuxd even when there is no Wi-Fi
/// device connection. It already knows the public key from TLS. A fresh nonce keeps the reply
/// from exposing a stable identifier. This is for list visibility only, never authorization.
public final class TrailMobileUSBIdentity {
    private static let log = TrailLogger(.client, "mobile-usb")
    private let source: DispatchSourceRead
    let port: UInt16

    public convenience init(subjectPublicKeyInfo: Data) throws {
        try self.init(subjectPublicKeyInfo: subjectPublicKeyInfo, port: 47411)
    }

    /// Listen before the first subscription can reach the Mac.
    init(subjectPublicKeyInfo: Data, port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure() }
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = Self.failure()
            close(fd)
            throw error
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 4) == 0 else {
            let error = Self.failure()
            close(fd)
            throw error
        }
        self.port = UInt16(bigEndian: address.sin_port)
        let hash = TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: subjectPublicKeyInfo)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "trail.mobile.usb"))
        source.setEventHandler { Self.answer(fd, keyHash: hash) }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }

    private static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func answer(_ fd: Int32, keyHash: [UInt8]) {
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else {
            log.debug("USB identity connection unavailable", ["errno": .public(Int(errno))])
            return
        }
        defer { close(peer) }
        var enabled: Int32 = 1
        let bytes = reply(keyHash: keyHash, nonce: TrailRemotePairingSAS.makeNonce())
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              send(peer, bytes, bytes.count, MSG_DONTWAIT) == bytes.count else {
            log.debug("USB identity reply incomplete", ["errno": .public(Int(errno))])
            return
        }
    }

    static func reply(keyHash: [UInt8], nonce: [UInt8]) -> [UInt8] {
        nonce + Array(SHA256.hash(data: Array("trail.mobile.usb.v1".utf8) + nonce + keyHash))
    }
}
#endif
