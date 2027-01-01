import Crypto
import Foundation

/// How a device's key and a computer's authority are written when both sides name them: raw SHA-256
/// digests. Pure: no I/O, no platform APIs beyond swift-crypto.
public enum TrailRemotePairingKey {
    /// The bytes of a digest and of a nonce.
    public static let length = 32

    /// 32 bytes from the system's cryptographically secure generator.
    public static func makeNonce() -> [UInt8] {
        SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }
    }

    /// SHA-256 of the key's SubjectPublicKeyInfo DER.
    public static func hash(subjectPublicKeyInfoDER: some DataProtocol) -> [UInt8] {
        Array(SHA256.hash(data: Array(subjectPublicKeyInfoDER)))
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
}
