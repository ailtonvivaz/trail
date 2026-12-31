#if canImport(Darwin)
import Darwin
import Foundation
import Testing
@testable import TrailClient

@Suite("Mobile identity over USB")
struct TrailMobileUSBIdentityTests {
    @Test("The reply agrees with the daemon and changes on every connection")
    func reply() throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/117
        let key = Data("test spki".utf8)
        let nonce = Array(UInt8(0)..<32)
        let digest = try #require(TrailRemotePairingSAS.bytes(
            hex: "1914e1631c4e9f76f56070ae16c550c8c4eb61f2d68b10fd2cff1b7b56de9669"
        ))
        let identity = try TrailMobileUSBIdentity(subjectPublicKeyInfo: key, port: 0)
        let first = try read(identity.port)
        let second = try read(identity.port)
        #expect(first != second)
        let hash = TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: key)
        #expect(TrailMobileUSBIdentity.reply(keyHash: hash, nonce: nonce) == nonce + digest)
        for bytes in [first, second] {
            #expect(bytes == TrailMobileUSBIdentity.reply(keyHash: hash, nonce: Array(bytes.prefix(32))))
        }
        withExtendedLifetime(identity) {}
    }

    @Test("A port already in use cannot be shared with another install")
    func conflict() throws {
        let key = Data("test spki".utf8)
        let identity = try TrailMobileUSBIdentity(subjectPublicKeyInfo: key, port: 0)
        defer { withExtendedLifetime(identity) {} }
        #expect(throws: POSIXError(.EADDRINUSE)) {
            try TrailMobileUSBIdentity(subjectPublicKeyInfo: key, port: identity.port)
        }
    }

    private func read(_ port: UInt16) throws -> [UInt8] {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        let configured = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        try #require(configured == 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0)
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = recv(fd, &buffer, 64, MSG_WAITALL)
        try #require(count == 64)
        return buffer
    }
}
#endif
