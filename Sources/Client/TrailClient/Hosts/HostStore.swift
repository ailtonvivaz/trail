import Foundation

/// Where paired hosts persist. The Keychain implementation serves iOS and macOS alike; tests use
/// `InMemoryHostStore`. Storage only: it never creates a key or signs anything (pairing does).
public protocol HostStore: Sendable {
    func records() throws -> [PairedHostRecord]
    /// Inserts or replaces the record with the same `daemonID`.
    func save(_ record: PairedHostRecord) throws
    /// Removes the record and the certificate issued for that host; the device key stays, since
    /// pairing again (or with another Mac) reuses it.
    func remove(daemonID: String) throws
    /// Keeps the certificate a Mac issued for this device, under that host alone.
    func storeCertificate(_ der: Data, daemonID: String) throws
    #if canImport(Security)
    /// The identity the stored certificate forms with the device key; nil before pairing finished.
    func identity(daemonID: String) -> TrailRemoteClientIdentity?
    #endif
}

/// A store that lives and dies with the process, for tests and previews. It keeps certificate
/// bytes but cannot form a `SecIdentity`, so `identity` is always nil.
public final class InMemoryHostStore: HostStore, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [String: PairedHostRecord] = [:]
    private var certificates: [String: Data] = [:]

    public init(records: [PairedHostRecord] = []) {
        for record in records { saved[record.daemonID] = record }
    }

    public func records() throws -> [PairedHostRecord] {
        lock.withLock { Array(saved.values) }
    }

    public func save(_ record: PairedHostRecord) throws {
        lock.withLock { saved[record.daemonID] = record }
    }

    public func remove(daemonID: String) throws {
        lock.withLock {
            saved[daemonID] = nil
            certificates[daemonID] = nil
        }
    }

    public func storeCertificate(_ der: Data, daemonID: String) throws {
        lock.withLock { certificates[daemonID] = der }
    }

    public func certificate(daemonID: String) -> Data? {
        lock.withLock { certificates[daemonID] }
    }

    #if canImport(Security)
    public func identity(daemonID: String) -> TrailRemoteClientIdentity? { nil }
    #endif
}
