import CryptoKit
import Foundation

/// Matches a Bonjour `_apple-mobdev2._tcp` advertisement to a pair record without any lockdown connection.
///
/// Mirrors MobileDevice's `AMDIsTXTRecordForUDID` and `idevice::mdns`: the phone advertises an `identifier`
/// and one or more `authTag` TXT values. An `authTag` is the first 8 bytes of
/// `HMAC<SHA256>(key, identifier)` where `key = HKDF<SHA512>(ikm: HostID, salt: empty, info: empty, 32 bytes)`
/// and `HostID` comes from this Mac's pair record. Only a host that holds the pair record can compute it.
public enum IOSPairingAuthTag: Sendable {
    private static let tagLength = 8

    /// True when any of `authTags` (base64 TXT values) is the tag of `identifier` for `hostID`.
    /// Values that are not base64 or do not decode to exactly 8 bytes are ignored.
    public static func matches(hostID: String, identifier: String, authTags: [String]) -> Bool {
        let expected = derive(hostID: hostID, identifier: identifier)
        return authTags.contains { tag in
            let trimmed = tag.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
            guard let decoded = Data(base64Encoded: trimmed), decoded.count == tagLength else { return false }
            return decoded == expected
        }
    }

    /// The 8-byte tag a phone with this pairing advertises for `identifier`.
    public static func derive(hostID: String, identifier: String) -> Data {
        let key = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(hostID.utf8)),
            outputByteCount: 32
        )
        let code = HMAC<SHA256>.authenticationCode(for: Data(identifier.utf8), using: key)
        return Data(code.prefix(tagLength))
    }
}
