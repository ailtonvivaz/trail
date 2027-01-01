import Foundation
import Testing
@testable import TrailClient

@Suite("Remote pairing digests")
struct TrailRemotePairingKeyTests {
    @Test("Nonces are 32 bytes and not repeated")
    func nonces() {
        let a = TrailRemotePairingKey.makeNonce(), b = TrailRemotePairingKey.makeNonce()
        #expect(a.count == TrailRemotePairingKey.length && b.count == TrailRemotePairingKey.length)
        #expect(a != b)
    }

    @Test("A key's hash is the SHA-256 of its SPKI DER")
    func hashOfSPKI() throws {
        // SHA-256("abc")
        let expected = TrailRemotePairingKey.bytes(hex: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(TrailRemotePairingKey.hash(subjectPublicKeyInfoDER: Data("abc".utf8)) == expected)
    }

    @Test("Only whole bytes of hex are a digest", arguments: ["0", "0g", "é"])
    func malformedHex(text: String) {
        #expect(TrailRemotePairingKey.bytes(hex: text) == nil)
    }
}
