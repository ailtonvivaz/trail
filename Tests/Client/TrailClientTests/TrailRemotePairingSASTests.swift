import Foundation
import Testing
@testable import TrailClient

/// The shared vectors live in `Tests/Support/pairing-sas-vectors.json` (inputs and expected
/// outputs as hex, computed independently with Python `hashlib`). The daemon's tests read the
/// same file by `#filePath` (`../Support/pairing-sas-vectors.json`) to prove both sides agree.
@Suite("Remote pairing SAS")
struct TrailRemotePairingSASTests {
    struct Vector: Decodable {
        let name: String
        let fp: String
        let kh: String
        let np: String
        let nm: String
        let commitment: String
        let code: String
    }

    struct VectorFile: Decodable { let vectors: [Vector] }

    static let vectors: [Vector] = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/pairing-sas-vectors.json")
        do {
            return try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url)).vectors
        } catch {
            Issue.record("Cannot load the SAS vectors at \(url.path): \(error)")
            return []
        }
    }()

    private func bytes(_ hex: String) throws -> [UInt8] {
        try #require(TrailRemotePairingSAS.bytes(hex: hex))
    }

    @Test("The vector file loads")
    func vectorsLoad() {
        #expect(Self.vectors.count >= 2)
    }

    @Test("Fixed vectors give the expected commitment and code", arguments: vectors)
    func vectorsMatch(_ vector: Vector) throws {
        let fp = try bytes(vector.fp), kh = try bytes(vector.kh)
        let np = try bytes(vector.np), nm = try bytes(vector.nm)

        let commitment = try TrailRemotePairingSAS.commitment(authorityFingerprint: fp, keyHash: kh, macNonce: nm)
        #expect(commitment == (try bytes(vector.commitment)))
        let code = try TrailRemotePairingSAS.code(authorityFingerprint: fp, keyHash: kh, deviceNonce: np, macNonce: nm)
        #expect(code == vector.code)
        #expect(code.count == 6)
    }

    @Test("A commitment verifies only for its own nonce, fingerprint and key hash")
    func verifyTrueAndFalse() throws {
        let fp = try bytes("00" + String(repeating: "11", count: 31))
        let kh = Array(repeating: UInt8(7), count: 32)
        let nm = TrailRemotePairingSAS.makeNonce()
        let commitment = try TrailRemotePairingSAS.commitment(authorityFingerprint: fp, keyHash: kh, macNonce: nm)

        #expect(TrailRemotePairingSAS.verify(commitment: commitment, authorityFingerprint: fp, keyHash: kh, macNonce: nm))
        #expect(!TrailRemotePairingSAS.verify(
            commitment: commitment, authorityFingerprint: fp, keyHash: kh, macNonce: TrailRemotePairingSAS.makeNonce()
        ))
        var otherFP = fp
        otherFP[31] ^= 1
        #expect(!TrailRemotePairingSAS.verify(commitment: commitment, authorityFingerprint: otherFP, keyHash: kh, macNonce: nm))
        var otherKey = kh
        otherKey[0] ^= 1
        #expect(!TrailRemotePairingSAS.verify(commitment: commitment, authorityFingerprint: fp, keyHash: otherKey, macNonce: nm))
        #expect(!TrailRemotePairingSAS.verify(commitment: Array(commitment.dropLast()), authorityFingerprint: fp, keyHash: kh, macNonce: nm))
        #expect(!TrailRemotePairingSAS.verify(commitment: commitment, authorityFingerprint: [1], keyHash: kh, macNonce: nm))
    }

    @Test("The code is stable for the same inputs and changes with either nonce")
    func codeStability() throws {
        let fp = Array(repeating: UInt8(1), count: 32), kh = Array(repeating: UInt8(2), count: 32)
        let np = Array(repeating: UInt8(3), count: 32), nm = Array(repeating: UInt8(4), count: 32)
        func code(_ np: [UInt8], _ nm: [UInt8]) throws -> String {
            try TrailRemotePairingSAS.code(authorityFingerprint: fp, keyHash: kh, deviceNonce: np, macNonce: nm)
        }
        #expect(try code(np, nm) == code(np, nm))
        // Swapping the nonces is a different input (order matters), unlike a symmetric mix.
        #expect(try code(np, nm) != code(nm, np))
        #expect(try code(np, nm).allSatisfy(\.isNumber))
    }

    @Test("Wrong lengths are refused, not hashed")
    func lengthsChecked() {
        #expect(throws: TrailRemotePairingSAS.InputError.self) {
            _ = try TrailRemotePairingSAS.commitment(authorityFingerprint: [], keyHash: [], macNonce: [])
        }
    }

    @Test("Nonces are 32 bytes and not repeated")
    func nonces() {
        let a = TrailRemotePairingSAS.makeNonce(), b = TrailRemotePairingSAS.makeNonce()
        #expect(a.count == 32 && b.count == 32)
        #expect(a != b)
    }

    @Test("keyHash is the SHA-256 of the SPKI DER")
    func keyHashOfSPKI() throws {
        // SHA-256("abc")
        let expected = try bytes("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: Data("abc".utf8)) == expected)
    }
}
