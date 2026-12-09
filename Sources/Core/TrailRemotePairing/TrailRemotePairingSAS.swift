import Crypto
import Foundation

/// The commit-then-reveal confirmation code of nearby pairing, shared by the device and the
/// daemon so both compute the same bytes. Pure: no I/O, no
/// platform APIs beyond swift-crypto, so it builds on macOS and iOS alike.
///
/// Notation: `fp` is the 32 raw bytes of the SHA-256 of the daemon authority's DER (not the hex
/// string); `kh` is the SHA-256 of the device key's SubjectPublicKeyInfo DER (`keyHash`); `Nm`
/// and `Np` are 32 random bytes from the Mac and the device. Every field has a fixed length and
/// the labels are fixed, so the concatenations are unambiguous.
///
///     Cm   = SHA-256("trail.pair.commit.v1" ‖ fp ‖ kh ‖ Nm)
///     d    = SHA-256("trail.pair.sas.v1"    ‖ fp ‖ kh ‖ Np ‖ Nm)
///     code = (big-endian UInt64 of d[0..<8]) mod 1_000_000, zero-padded to 6 digits
///
/// The labels are ASCII bytes with no terminator or length prefix.
public enum TrailRemotePairingSAS {
    public static let commitLabel = "trail.pair.commit.v1"
    public static let codeLabel = "trail.pair.sas.v1"
    public static let fingerprintLength = 32
    public static let keyHashLength = 32
    public static let nonceLength = 32

    public enum InputError: Error, Equatable, Sendable {
        case invalidLength(field: String, expected: Int, actual: Int)
    }

    /// 32 bytes from the system's cryptographically secure generator.
    public static func makeNonce() -> [UInt8] {
        SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }
    }

    /// `kh`: SHA-256 of the key's SubjectPublicKeyInfo DER.
    public static func keyHash(subjectPublicKeyInfoDER: some DataProtocol) -> [UInt8] {
        Array(SHA256.hash(data: Array(subjectPublicKeyInfoDER)))
    }

    /// `Cm`, what the Mac commits to before it sees the device's nonce.
    public static func commitment(
        authorityFingerprint: [UInt8],
        keyHash: [UInt8],
        macNonce: [UInt8]
    ) throws -> [UInt8] {
        try check(authorityFingerprint, fingerprintLength, "authorityFingerprint")
        try check(keyHash, keyHashLength, "keyHash")
        try check(macNonce, nonceLength, "macNonce")
        return digest(commitLabel, authorityFingerprint, keyHash, macNonce)
    }

    /// Whether `commitment` is the one `macNonce` opens, compared in constant time. Malformed
    /// inputs are simply not a match.
    public static func verify(
        commitment: [UInt8],
        authorityFingerprint: [UInt8],
        keyHash: [UInt8],
        macNonce: [UInt8]
    ) -> Bool {
        guard let expected = try? Self.commitment(
            authorityFingerprint: authorityFingerprint, keyHash: keyHash, macNonce: macNonce
        ) else { return false }
        return constantTimeEqual(expected, commitment)
    }

    /// The six digits both screens show, zero-padded ("007 042" is shown by the UI, not here).
    public static func code(
        authorityFingerprint: [UInt8],
        keyHash: [UInt8],
        deviceNonce: [UInt8],
        macNonce: [UInt8]
    ) throws -> String {
        try check(authorityFingerprint, fingerprintLength, "authorityFingerprint")
        try check(keyHash, keyHashLength, "keyHash")
        try check(deviceNonce, nonceLength, "deviceNonce")
        try check(macNonce, nonceLength, "macNonce")
        let d = digest(codeLabel, authorityFingerprint, keyHash, deviceNonce, macNonce)
        let value = d.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 1_000_000
        let text = String(value)
        return String(repeating: "0", count: 6 - text.count) + text
    }

    /// Raw bytes of a lowercase or uppercase hex string (the form fingerprints travel in), nil
    /// when it is not valid hex.
    public static func bytes(hex: String) -> [UInt8]? {
        guard hex.utf8.count.isMultiple(of: 2) else { return nil }
        var result: [UInt8] = []
        var iterator = hex.utf8.makeIterator()
        while let high = iterator.next(), let low = iterator.next() {
            guard let h = nibble(high), let l = nibble(low) else { return nil }
            result.append(h << 4 | l)
        }
        return result
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: c - 0x30
        case 0x61...0x66: c - 0x61 + 10
        case 0x41...0x46: c - 0x41 + 10
        default: nil
        }
    }

    private static func digest(_ label: String, _ parts: [UInt8]...) -> [UInt8] {
        var hasher = SHA256()
        hasher.update(data: Array(label.utf8))
        for part in parts { hasher.update(data: part) }
        return Array(hasher.finalize())
    }

    private static func check(_ value: [UInt8], _ expected: Int, _ field: String) throws {
        guard value.count == expected else {
            throw InputError.invalidLength(field: field, expected: expected, actual: value.count)
        }
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}
