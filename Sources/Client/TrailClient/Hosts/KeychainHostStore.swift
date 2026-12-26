import Foundation
#if canImport(Security)
import Security
import TrailLogging

/// `HostStore` in the Keychain, this device only. One generic-password item per paired Mac
/// (service `Self.service`, account = daemon ID) and one certificate per Mac (label
/// `Trail client certificate <daemon ID>`), so two Macs never overwrite each other. The device key
/// is shared by all hosts (its public half is what each Mac's authority certifies) and is created
/// by pairing, not here.
///
/// Thin on purpose: `SecItem` needs an app's keychain entitlements, which `swift test` lacks, so
/// this type is exercised only inside the apps. Everything with logic lives in `HostDirectory`.
public struct KeychainHostStore: HostStore {
    static let service = "app.vivaz.trail.paired-host"
    static let certificateLabelPrefix = "Trail client certificate "
    // The single-Mac layout of Trail Mobile, read once by `migrateLegacyRecord()`.
    static let legacyService = "app.vivaz.trail.remote.paired-mac"
    static let legacyCertificateLabel = "Trail Remote client certificate"

    private static let logger = TrailLogger(.client, "host-keychain")

    public init() {}

    public func records() throws -> [PairedHostRecord] {
        var items: CFTypeRef?
        let status = SecItemCopyMatching(Self.base([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]) as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let list = items as? [Data] else {
            throw HostStoreError(step: "list paired hosts", status: status)
        }
        return list.compactMap { data in
            do {
                return try JSONDecoder().decode(PairedHostRecord.self, from: data)
            } catch {
                Self.logger.debug("A paired host record is damaged; skipped.", ["errorType": .type(of: error)])
                return nil
            }
        }
    }

    public func save(_ record: PairedHostRecord) throws {
        let data = try JSONEncoder().encode(record)
        let match = Self.base([kSecAttrAccount as String: record.daemonID])
        let update = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw HostStoreError(step: "update paired host", status: update) }
        let status = SecItemAdd(Self.base([
            kSecAttrAccount as String: record.daemonID,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]) as CFDictionary, nil)
        guard status == errSecSuccess else { throw HostStoreError(step: "save paired host", status: status) }
    }

    public func remove(daemonID: String) throws {
        let record = SecItemDelete(Self.base([kSecAttrAccount as String: daemonID]) as CFDictionary)
        guard record == errSecSuccess || record == errSecItemNotFound else {
            throw HostStoreError(step: "remove paired host", status: record)
        }
        let certificate = SecItemDelete(Self.certificateQuery(daemonID: daemonID) as CFDictionary)
        guard certificate == errSecSuccess || certificate == errSecItemNotFound else {
            throw HostStoreError(step: "remove host certificate", status: certificate)
        }
    }

    /// Adds the new certificate first and only then removes the older ones, so a failed add leaves
    /// the device with the certificate it had. A renewal has a new serial, so both can briefly share
    /// the label; the old ones are removed by value, never by label.
    public func storeCertificate(_ der: Data, daemonID: String) throws {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw HostStoreError(step: "the computer's certificate is not DER", status: nil)
        }
        var previous: CFTypeRef?
        var listing = Self.certificateQuery(daemonID: daemonID)
        listing[kSecReturnRef as String] = true
        listing[kSecMatchLimit as String] = kSecMatchLimitAll
        let listed = SecItemCopyMatching(listing as CFDictionary, &previous)
        if listed != errSecSuccess, listed != errSecItemNotFound {
            Self.logger.debug("The previous certificates could not be listed.", ["status": .public(Int(listed))])
        }

        var attributes = Self.certificateQuery(daemonID: daemonID)
        attributes[kSecValueRef as String] = certificate
        let added = SecItemAdd(attributes as CFDictionary, nil)
        // The same certificate stored again is already what is wanted.
        guard added == errSecSuccess || added == errSecDuplicateItem else {
            throw HostStoreError(step: "store certificate", status: added)
        }
        guard added == errSecSuccess else { return }

        for old in (previous as? [SecCertificate]) ?? [] {
            var delete = Self.certificateQuery(daemonID: daemonID)
            delete[kSecValueRef as String] = old
            let status = SecItemDelete(delete as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound {
                Self.logger.debug("An old certificate was not removed.", ["status": .public(Int(status))])
            }
        }
    }

    public func identity(daemonID: String) -> TrailRemoteClientIdentity? {
        var item: CFTypeRef?
        var query = Self.certificateQuery(daemonID: daemonID)
        query[kSecClass as String] = kSecClassIdentity
        query[kSecReturnRef as String] = true
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item else {
            Self.logger.debug("No client identity for the host.", ["status": .public(Int(status))])
            return nil
        }
        return TrailRemoteClientIdentity(item as! SecIdentity) // swiftlint:disable:this force_cast
    }

    // MARK: - One-shot migration

    /// Moves the single-Mac record Trail Mobile kept before hosts into this layout, once: the old
    /// record becomes one item under its daemon ID, its certificate is relabelled for that
    /// daemon, and the old record goes. Nothing is read from the old layout afterwards. Returns
    /// the migrated record, or nil when there was nothing to migrate.
    @discardableResult
    public func migrateLegacyRecord() throws -> PairedHostRecord? {
        var item: CFTypeRef?
        let legacyQuery = Self.legacyBase([kSecReturnData as String: true])
        let status = SecItemCopyMatching(legacyQuery as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw HostStoreError(step: "read legacy paired Mac", status: status)
        }
        let record: PairedHostRecord
        do {
            record = try JSONDecoder().decode(LegacyPairedMac.self, from: data).record
        } catch {
            // Pre-launch: an unreadable old record is dropped, the person pairs again.
            Self.logger.debug("The legacy paired Mac record is damaged; dropped.", ["errorType": .type(of: error)])
            Self.deleteLoggingFailure(Self.legacyBase([:]), what: "damaged legacy record")
            return nil
        }
        try save(record)
        let relabel = SecItemUpdate(
            [kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: Self.legacyCertificateLabel] as CFDictionary,
            [kSecAttrLabel as String: Self.certificateLabelPrefix + record.daemonID] as CFDictionary
        )
        if relabel != errSecSuccess {
            Self.logger.debug("The legacy certificate was not relabelled.", ["status": .public(Int(relabel))])
        }
        Self.deleteLoggingFailure(Self.legacyBase([:]), what: "legacy record")
        return record
    }

    private static func deleteLoggingFailure(_ query: [String: Any], what: StaticString) {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            logger.debug("A Keychain delete failed.", ["item": .public(what), "status": .public(Int(status))])
        }
    }

    // MARK: - Queries

    private static func base(_ extra: [String: Any]) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query.merging(extra) { _, new in new }
    }

    private static func legacyBase(_ extra: [String: Any]) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: legacyService]
            .merging(extra) { _, new in new }
    }

    private static func certificateQuery(daemonID: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certificateLabelPrefix + daemonID,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }
}

/// The record Trail Mobile stored for its one Mac, before hosts.
private struct LegacyPairedMac: Decodable {
    let daemonID: String
    let name: String
    let hosts: [String]
    let port: Int
    let fingerprint: String
    let clientID: String
    let certificateRenewedAt: Date?
    let certificateExpiresAt: Date?

    var record: PairedHostRecord {
        PairedHostRecord(
            daemonID: daemonID, name: name, addresses: hosts, port: port, fingerprint: fingerprint,
            clientID: clientID, certificateRenewedAt: certificateRenewedAt,
            certificateExpiresAt: certificateExpiresAt
        )
    }
}

public struct HostStoreError: Error, CustomStringConvertible, Sendable {
    let step: String
    let status: OSStatus?

    public var description: String {
        status.map { "Keychain: \(step) (\($0))" } ?? "Keychain: \(step)"
    }
}
#endif
