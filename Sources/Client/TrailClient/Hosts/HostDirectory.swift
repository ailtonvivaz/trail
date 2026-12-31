import Foundation
import TrailLogging

/// The hosts this process knows: the local one, when it has one (the iOS app has none), and every
/// paired Mac. The one place that persists pairings, for iOS and macOS alike; surfaces and the CLI
/// resolve a `HostConnection` from a host it hands out.
///
/// It stores and hands out. It never creates a key or signs a request: pairing does that, then
/// calls `add`.
public enum HostDirectoryError: Error, Equatable, Sendable {
    /// A Mac with this daemon ID is paired under another authority fingerprint.
    case authorityChanged(daemonID: String)
}

public actor HostDirectory {
    private static let logger = TrailLogger(.client, "host-directory")

    private let store: any HostStore
    private let local: TrailHost?
    private var observers: [UUID: AsyncStream<[TrailHost]>.Continuation] = [:]

    public init(store: any HostStore, local: TrailHost? = nil) {
        self.store = store
        self.local = local
    }

    /// The local host first when there is one, then paired Macs by name.
    public func hosts() throws -> [TrailHost] {
        var result: [TrailHost] = []
        if let local { result.append(local) }
        #if canImport(Security)
        for record in try pairedRecords() {
            if let host = host(for: record, address: record.addresses.first) { result.append(host) }
        }
        #endif
        return result
    }

    public func host(id: String) throws -> TrailHost? {
        try hosts().first { $0.id == id }
    }

    /// Paired Macs, sorted by name then daemon ID so the order is stable.
    public func pairedRecords() throws -> [PairedHostRecord] {
        try store.records().sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.daemonID < $1.daemonID : order == .orderedAscending
        }
    }

    #if canImport(Security)
    /// One host per known address of a paired Mac, the last that worked first, for a connection
    /// that tries them in turn.
    public func candidates(id: String) throws -> [TrailHost] {
        guard let record = try store.records().first(where: { $0.daemonID == id }) else { return [] }
        return record.addresses.compactMap { host(for: record, address: $0) }
    }

    /// Verifies a freshly resolved route with this pairing before promoting it. The directory
    /// publishes a changed route to the catalog. Returns true for an unchanged, verified route
    /// so the catalog can restart that connection in place.
    func confirmRediscoveredAddress(
        _ address: String, port: Int, id: String, fingerprintPrefix: String?,
        verify: @Sendable (TrailRemoteEndpoint) async throws -> Void = {
            _ = try await TrailClient(remote: $0).ensureDaemon()
        }
    ) async throws -> Bool {
        guard let record = try store.records().first(where: { $0.daemonID == id }),
              let paired = host(for: record, address: record.addresses.first),
              paired.matchesBonjour(id: id, fingerprintPrefix: fingerprintPrefix),
              case let .remote(saved) = paired.kind
        else { return false }

        let endpoint = TrailRemoteEndpoint(
            host: address, port: port, authorityFingerprint: saved.authorityFingerprint,
            clientIdentity: saved.clientIdentity
        )
        try await verify(endpoint)
        try Task.checkCancellation()

        // A rename or certificate renewal may have landed during verification. Keep its changes,
        // but discard the result if the pairing or the preferred route was replaced meanwhile.
        guard var current = try store.records().first(where: { $0.daemonID == id }),
              current.fingerprint == record.fingerprint, current.clientID == record.clientID,
              current.addresses == record.addresses, current.port == record.port
        else { return false }
        guard saved.host != address || saved.port != port else { return true }
        Self.promote(address: address, in: &current)
        current.port = port
        try store.save(current)
        changed()
        return false
    }
    #endif

    /// Refuses a pairing that would take over a Mac already paired under the same daemon ID with
    /// another authority: a link or QR can claim any ID, so a different CA is not "our Mac paired
    /// again" but a stranger answering for it. The person forgets the Mac first to pair a reinstalled
    /// one.
    public func checkPairing(daemonID: String, fingerprint: String) throws {
        guard let existing = try store.records().first(where: { $0.daemonID == daemonID }),
              existing.fingerprint != fingerprint.lowercased()
        else { return }
        Self.logger.debug("Pairing refused: the computer's authority changed.", ["host": .id(daemonID)])
        throw HostDirectoryError.authorityChanged(daemonID: daemonID)
    }

    /// Adds a paired Mac, or replaces the one with the same daemon ID and authority (pairing
    /// again). Throws `authorityChanged` for the same ID under another authority.
    public func add(_ record: PairedHostRecord) throws {
        try checkPairing(daemonID: record.daemonID, fingerprint: record.fingerprint)
        try store.save(record)
        changed()
    }

    /// The authority check and both writes share the directory's isolation. A different
    /// pairing cannot change the saved pin between checking it and installing the certificate.
    public func add(_ record: PairedHostRecord, certificate: Data) throws {
        try checkPairing(daemonID: record.daemonID, fingerprint: record.fingerprint)
        try store.storeCertificate(certificate, daemonID: record.daemonID)
        try store.save(record)
        changed()
    }

    /// Changes one paired Mac's record (a rename, a renewed certificate's dates). No-op if unknown.
    public func update(id: String, _ change: (inout PairedHostRecord) -> Void) throws {
        guard var record = try store.records().first(where: { $0.daemonID == id }) else {
            Self.logger.debug("Update for an unknown host ignored.", ["host": .id(id)])
            return
        }
        change(&record)
        try store.save(record)
        changed()
    }

    /// Records that `address` just worked for this Mac, so it is tried first next time.
    public func noteReached(address: String, id: String) throws {
        try update(id: id) { Self.promote(address: address, in: &$0) }
    }

    private static func promote(address: String, in record: inout PairedHostRecord) {
        guard record.addresses.first != address else { return }
        record.addresses.removeAll { $0 == address }
        record.addresses.insert(address, at: 0)
    }

    /// Keeps the certificate this Mac issued, with its dates; hosts handed out afterwards carry the
    /// new identity.
    public func storeCertificate(_ der: Data, id: String, renewedAt: Date, expiresAt: Date?) throws {
        try store.storeCertificate(der, daemonID: id)
        try update(id: id) { record in
            record.certificateRenewedAt = renewedAt
            record.certificateExpiresAt = expiresAt
        }
    }

    /// Forgets a paired Mac and its certificate. The local host cannot be forgotten.
    public func forget(id: String) throws {
        try store.remove(daemonID: id)
        changed()
    }

    /// The host list now, then again after every change. Latest wins if the consumer is slow.
    public func changes() -> AsyncStream<[TrailHost]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [TrailHost].self, bufferingPolicy: .bufferingNewest(1))
        do {
            continuation.yield(try hosts())
        } catch {
            Self.logger.debug("The first host list could not be read.", ["errorType": .type(of: error)])
        }
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    // MARK: - Private

    #if canImport(Security)
    private func host(for record: PairedHostRecord, address: String?) -> TrailHost? {
        guard let address else { return nil }
        return .remote(
            id: record.daemonID,
            name: record.name,
            endpoint: TrailRemoteEndpoint(
                host: address,
                port: record.port,
                authorityFingerprint: record.fingerprint,
                clientIdentity: store.identity(daemonID: record.daemonID)
            )
        )
    }
    #endif

    private func changed() {
        let list: [TrailHost]
        do {
            list = try hosts()
        } catch {
            Self.logger.debug("The host list could not be read after a change.", ["errorType": .type(of: error)])
            return
        }
        for continuation in observers.values { continuation.yield(list) }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }
}
