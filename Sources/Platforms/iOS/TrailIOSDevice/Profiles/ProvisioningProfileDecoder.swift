import Foundation
import Security

public enum ProvisioningProfileDecodingError: Error, Sendable, Hashable {
    /// Not a CMS envelope and not a property list.
    case notAProfile(String)
    /// The plist lacks a field every profile has.
    case missingField(String)
}

/// Decodes a `.mobileprovision`: a CMS (PKCS#7) envelope around an XML plist. The signature is not
/// validated (Trail only reads it; the device and `installd` are the authority). A bare plist is also
/// accepted, which is what fixtures use.
public enum ProvisioningProfileDecoder {
    public static func decode(_ data: Data) throws -> ProvisioningProfile {
        let plist = try plistData(from: data)
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: plist, options: [], format: nil)
        } catch {
            throw ProvisioningProfileDecodingError.notAProfile("plist: \(error.localizedDescription)")
        }
        guard let root = object as? [String: Any] else {
            throw ProvisioningProfileDecodingError.notAProfile("root is not a dictionary")
        }
        guard let expiration = root["ExpirationDate"] as? Date else {
            throw ProvisioningProfileDecodingError.missingField("ExpirationDate")
        }
        guard let uuid = root["UUID"] as? String else {
            throw ProvisioningProfileDecodingError.missingField("UUID")
        }
        let entitlements = root["Entitlements"] as? [String: Any]
        let teams = root["TeamIdentifier"] as? [String]
        return ProvisioningProfile(
            name: root["Name"] as? String ?? "",
            uuid: uuid,
            teamIdentifier: teams?.first,
            applicationIdentifier: entitlements?["application-identifier"] as? String,
            creationDate: root["CreationDate"] as? Date,
            expirationDate: expiration,
            provisionedDevices: root["ProvisionedDevices"] as? [String],
            provisionsAllDevices: root["ProvisionsAllDevices"] as? Bool ?? false,
            getTaskAllow: entitlements?["get-task-allow"] as? Bool ?? false
        )
    }

    /// The plist bytes inside the CMS envelope, or `data` itself when it already is a plist.
    static func plistData(from data: Data) throws -> Data {
        if looksLikePlist(data) { return data }
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder else {
            throw ProvisioningProfileDecodingError.notAProfile("CMSDecoderCreate failed")
        }
        let updated = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return CMSDecoderUpdateMessage(decoder, base, raw.count)
        }
        guard updated == errSecSuccess else {
            throw ProvisioningProfileDecodingError.notAProfile("CMS update status \(updated)")
        }
        let finalized = CMSDecoderFinalizeMessage(decoder)
        guard finalized == errSecSuccess else {
            throw ProvisioningProfileDecodingError.notAProfile("CMS finalize status \(finalized)")
        }
        var content: CFData?
        guard CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content else {
            throw ProvisioningProfileDecodingError.notAProfile("CMS has no content")
        }
        return content as Data
    }

    private static func looksLikePlist(_ data: Data) -> Bool {
        let head = data.prefix(64)
        if head.starts(with: Data("bplist".utf8)) { return true }
        guard let text = String(data: head, encoding: .utf8) else { return false }
        let trimmed = text.drop { $0.isWhitespace }
        return trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<plist")
    }
}
