import Foundation
import Testing
@testable import TrailClient

@Suite("HostDirectory")
struct HostDirectoryTests {
    private func record(_ id: String, name: String, addresses: [String] = ["10.0.0.1"]) -> PairedHostRecord {
        PairedHostRecord(
            daemonID: id, name: name, addresses: addresses, port: 7777,
            fingerprint: "AB\(id)", clientID: "client-\(id)"
        )
    }

    @Test("A changed authority cannot replace a saved host or its certificate")
    func pairingUnderAnotherAuthority() async throws {
        let saved = record("a", name: "Studio")
        let store = InMemoryHostStore()
        let directory = HostDirectory(store: store)
        try await directory.add(saved, certificate: Data([1]))
        let other = PairedHostRecord(
            daemonID: saved.id, name: saved.name, addresses: saved.addresses, port: saved.port,
            fingerprint: "different", clientID: "client-b"
        )
        await #expect(throws: HostDirectoryError.authorityChanged(daemonID: saved.id)) {
            try await directory.add(other, certificate: Data([2]))
        }
        #expect(try await directory.pairedRecords() == [saved])
        #expect(store.certificate(daemonID: saved.id) == Data([1]))
    }

    @Test("Two Macs coexist and forgetting one keeps the other and its certificate")
    func twoMacsThenForgetOne() async throws {
        let store = InMemoryHostStore()
        let directory = HostDirectory(store: store)
        try await directory.add(record("a", name: "Studio"))
        try await directory.add(record("b", name: "Laptop"))
        try await directory.storeCertificate(Data([1]), id: "a", renewedAt: Date(), expiresAt: nil)
        try await directory.storeCertificate(Data([2]), id: "b", renewedAt: Date(), expiresAt: nil)

        #expect(try await directory.hosts().map(\.id) == ["b", "a"])
        #expect(store.certificate(daemonID: "a") == Data([1]))
        #expect(store.certificate(daemonID: "b") == Data([2]))

        try await directory.forget(id: "a")
        #expect(try await directory.hosts().map(\.id) == ["b"])
        #expect(store.certificate(daemonID: "a") == nil)
        #expect(store.certificate(daemonID: "b") == Data([2]))
    }

    @Test("A successful address moves to the front and persists")
    func addressesReorder() async throws {
        let directory = HostDirectory(store: InMemoryHostStore())
        try await directory.add(record("a", name: "Studio", addresses: ["10.0.0.1", "10.0.0.2", "studio.local"]))
        try await directory.noteReached(address: "studio.local", id: "a")
        #expect(try await directory.pairedRecords().first?.addresses == ["studio.local", "10.0.0.1", "10.0.0.2"])
        let candidates = try await directory.candidates(id: "a")
        #expect(candidates.count == 3)
        if case let .remote(endpoint) = candidates[0].kind {
            #expect(endpoint.host == "studio.local")
            #expect(endpoint.authorityFingerprint == "aba")
            #expect(endpoint.port == 7777)
        } else {
            Issue.record("Expected a remote host.")
        }
        // Reaching the first address again changes nothing.
        try await directory.noteReached(address: "studio.local", id: "a")
        #expect(try await directory.pairedRecords().first?.addresses.first == "studio.local")
    }

    @Test("Rediscovery promotes the authenticated route and publishes it with the full pin")
    func promotesVerifiedRoute() async throws {
        let original = rediscoverableRecord()
        let directory = HostDirectory(store: InMemoryHostStore(records: [original]))
        var changes = await directory.changes().makeAsyncIterator()
        _ = await changes.next()

        let sameRoute = try await directory.confirmRediscoveredAddress(
            "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789ABCDEF"
        ) { endpoint in
            #expect(endpoint.host == "172.20.10.2")
            #expect(endpoint.port == 7788)
            #expect(endpoint.authorityFingerprint == original.fingerprint)
            #expect(endpoint.authorityObservation == nil)
        }

        #expect(!sameRoute)
        let updated = try #require(await changes.next()?.first)
        guard case let .remote(endpoint) = updated.kind else {
            Issue.record("Expected a remote host.")
            return
        }
        #expect(endpoint.host == "172.20.10.2")
        #expect(endpoint.port == 7788)
        let saved = try #require(await directory.pairedRecords().first)
        #expect(saved.addresses == ["172.20.10.2", "10.0.0.1"])
        #expect(saved.clientID == original.clientID)
        #expect(saved.fingerprint == original.fingerprint)

        #expect(try await directory.confirmRediscoveredAddress(
            "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef", verify: { _ in }
        ))
    }

    @Test("Rediscovery keeps the old route when the TXT record or TLS verification fails")
    func keepsUnverifiedRoute() async throws {
        struct AuthenticationFailed: Error {}
        let original = rediscoverableRecord()
        let directory = HostDirectory(store: InMemoryHostStore(records: [original]))

        for prefix in [nil, "", "0123", "f123456789abcdef"] {
            _ = try await directory.confirmRediscoveredAddress(
                "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: prefix
            ) { _ in Issue.record("An unmatched announcement must not reach TLS.") }
        }
        await #expect(throws: AuthenticationFailed.self) {
            try await directory.confirmRediscoveredAddress(
                "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef"
            ) { _ in throw AuthenticationFailed() }
        }
        #expect(try await directory.pairedRecords() == [original])
    }

    @Test("A rediscovery in flight leaves a replacement pairing intact")
    func keepsReplacementPairing() async throws {
        let original = rediscoverableRecord()
        let replacement = PairedHostRecord(
            daemonID: original.id, name: original.name, addresses: ["192.168.1.9"], port: original.port,
            fingerprint: original.fingerprint, clientID: "replacement-client"
        )
        let directory = HostDirectory(store: InMemoryHostStore(records: [original]))

        _ = try await directory.confirmRediscoveredAddress(
            "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef"
        ) { _ in try await directory.add(replacement) }

        #expect(try await directory.pairedRecords() == [replacement])
    }

    private func rediscoverableRecord() -> PairedHostRecord {
        PairedHostRecord(
            daemonID: "studio-id", name: "Studio", addresses: ["10.0.0.1"], port: 7777,
            fingerprint: String(repeating: "0123456789abcdef", count: 4), clientID: "studio-client"
        )
    }

    @Test("The change stream yields the current list, then each change")
    func changeStream() async throws {
        let directory = HostDirectory(store: InMemoryHostStore())
        var iterator = await directory.changes().makeAsyncIterator()
        #expect(await iterator.next()?.isEmpty == true)

        try await directory.add(record("a", name: "Studio"))
        #expect(await iterator.next()?.map(\.id) == ["a"])

        try await directory.update(id: "a") { $0.name = "Renamed" }
        #expect(await iterator.next()?.first?.name == "Renamed")

        try await directory.forget(id: "a")
        #expect(await iterator.next()?.isEmpty == true)
    }

    @Test("The local host is always listed first, and cannot be forgotten")
    func localAlwaysListed() async throws {
        let directory = HostDirectory(store: InMemoryHostStore(), local: .local(name: "This Mac"))
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID])
        try await directory.add(record("a", name: "Studio"))
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID, "a"])
        try await directory.forget(id: TrailHost.localID)
        try await directory.forget(id: "a")
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID])
    }

    @Test("A process without a local host lists only paired Macs")
    func noLocalHost() async throws {
        let directory = HostDirectory(store: InMemoryHostStore(records: [record("a", name: "Studio")]))
        #expect(try await directory.hosts().map(\.id) == ["a"])
        #expect(try await directory.host(id: "missing") == nil)
    }

    @Test("Certificate dates update the record")
    func certificateDates() async throws {
        let directory = HostDirectory(store: InMemoryHostStore())
        try await directory.add(record("a", name: "Studio"))
        let renewed = Date(timeIntervalSince1970: 100), expires = Date(timeIntervalSince1970: 900)
        try await directory.storeCertificate(Data([9]), id: "a", renewedAt: renewed, expiresAt: expires)
        let saved = try await directory.pairedRecords().first
        #expect(saved?.certificateRenewedAt == renewed)
        #expect(saved?.certificateExpiresAt == expires)
    }

    @Test("Pairing again keeps the Mac; another authority under the same ID is refused")
    func anotherAuthorityIsRefused() async throws {
        let directory = HostDirectory(store: InMemoryHostStore())
        let original = record("a", name: "Studio")
        try await directory.add(original)
        try await directory.add(original)
        let stranger = PairedHostRecord(
            daemonID: "a", name: "Studio", addresses: ["10.0.0.9"], port: original.port,
            fingerprint: String(repeating: "f", count: 64), clientID: original.clientID,
            certificateRenewedAt: original.certificateRenewedAt
        )
        await #expect(throws: HostDirectoryError.authorityChanged(daemonID: "a")) {
            try await directory.add(stranger)
        }
        #expect(try await directory.pairedRecords().first?.fingerprint == original.fingerprint)
    }
}
