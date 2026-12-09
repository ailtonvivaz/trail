import Foundation
#if canImport(Security)
import CryptoKit
import Security

/// What a device needs to ask a Mac to pair: a PKCS#10 certificate signing request for its
/// P-256 key, signed by that key (which may live in the Secure Enclave, so only `SecKey`
/// signing is used), and the six-digit code both screens show.
public enum TrailRemotePairingRequestBuilder {
    /// DER of a PKCS#10 request with subject `CN=<commonName>` and no attributes.
    public static func signingRequest(privateKey: SecKey, commonName: String) throws -> Data {
        let info = DER.sequence([
            DER.integer(0),
            DER.sequence([DER.set([DER.sequence([DER.oid([2, 5, 4, 3]), DER.utf8String(commonName)])])]),
            try subjectPublicKeyInfo(privateKey: privateKey),
            DER.contextConstructed(0, []),
        ])
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey, .ecdsaSignatureMessageX962SHA256, info as CFData, &error
        ) as Data? else {
            throw TrailClientError(
                code: .internal,
                message: "The device key could not sign the pairing request.",
                details: [.init(key: "reason", value: error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown")]
            )
        }
        return DER.sequence([info, DER.sequence([DER.oid(ecdsaWithSHA256)]), DER.bitString(signature)])
    }

    /// The key's SubjectPublicKeyInfo DER: what the daemon fingerprints the client by.
    public static func subjectPublicKeyInfo(privateKey: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let x963 = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              x963.count == 65
        else {
            throw TrailClientError(code: .internal, message: "The device key is not a P-256 key.")
        }
        return DER.sequence([DER.sequence([DER.oid(ecPublicKey), DER.oid(prime256v1)]), DER.bitString(x963)])
    }

    /// Six digits from the pairing secret and the device's key, as the Mac computes them.
    public static func confirmationCode(secret: String, subjectPublicKeyInfoDER: Data) -> String {
        let digest = Array(SHA256.hash(data: Data(secret.utf8) + subjectPublicKeyInfoDER))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let code = String(value % 1_000_000)
        return String(repeating: "0", count: 6 - code.count) + code
    }

    private static let ecPublicKey: [UInt64] = [1, 2, 840, 10045, 2, 1]
    private static let prime256v1: [UInt64] = [1, 2, 840, 10045, 3, 1, 7]
    private static let ecdsaWithSHA256: [UInt64] = [1, 2, 840, 10045, 4, 3, 2]
}

/// The few DER encodings a signing request needs.
enum DER {
    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func contextConstructed(_ tag: UInt8, _ items: [Data]) -> Data { tlv(0xA0 | tag, items.reduce(Data(), +)) }
    static func utf8String(_ text: String) -> Data { tlv(0x0C, Data(text.utf8)) }
    static func bitString(_ bytes: Data) -> Data { tlv(0x03, Data([0]) + bytes) }

    static func integer(_ value: UInt8) -> Data {
        // Non-negative: a high bit needs a leading zero.
        tlv(0x02, value & 0x80 == 0 ? Data([value]) : Data([0, value]))
    }

    static func oid(_ arcs: [UInt64]) -> Data {
        var body = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(arc & 0x7F)]
            var rest = arc >> 7
            while rest > 0 {
                chunk.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
                rest >>= 7
            }
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    static func tlv(_ tag: UInt8, _ value: Data) -> Data {
        var out = Data([tag])
        let count = value.count
        if count < 0x80 {
            out.append(UInt8(count))
        } else {
            var length: [UInt8] = []
            var rest = count
            while rest > 0 {
                length.insert(UInt8(rest & 0xFF), at: 0)
                rest >>= 8
            }
            out.append(0x80 | UInt8(length.count))
            out.append(contentsOf: length)
        }
        return out + value
    }
}
#endif
