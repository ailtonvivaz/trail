import Foundation
import Security

/// This device's client key: the Secure Enclave key that never leaves it, shared by every Mac it
/// pairs with (each Mac certifies its public half). The paired Macs and the certificates they
/// issued live in `KeychainHostStore` (TrailClient), one per Mac.
enum DeviceKey {
    // Unchanged since the single-Mac app: a Mac paired back then keeps working with its key.
    private static let keyTag = Data("app.vivaz.trail.remote.client-key".utf8)

    // MARK: - Key

    /// The device's P-256 key, created in the Secure Enclave on first use.
    static func clientKey() throws -> SecKey {
        var item: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item {
            return item as! SecKey // swiftlint:disable:this force_cast
        }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error
        ) else { throw KeychainError("access control", error) }
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessControl as String: access,
            ],
        ]
        #if !targetEnvironment(simulator)
        attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
        #endif
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw KeychainError("create key", error)
        }
        return key
    }
}

struct KeychainError: Error, CustomStringConvertible {
    let description: String

    init(_ step: String, _ error: Unmanaged<CFError>? = nil, status: OSStatus? = nil) {
        var text = "Keychain: \(step)"
        if let status { text += " (\(status))" }
        if let error { text += ": \(error.takeRetainedValue())" }
        description = text
    }
}
