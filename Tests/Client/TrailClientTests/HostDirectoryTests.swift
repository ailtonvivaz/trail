// Paired Macs are listed where the remote-access client exists (Apple platforms, `Security`):
// off them `HostDirectory` lists only the local host, by design.
#if canImport(Security)
    private let listsPairedHosts = true
#else
    private let listsPairedHosts = false
#endif

import Foundation
import Testing
@testable import TrailClient

@Suite("HostDirectory")
struct HostDirectoryTests {
    func record(_ id: String, name: String, addresses: [String] = ["10.0.0.1"]) -> PairedHostRecord {
        PairedHostRecord(
            daemonID: id, name: name, addresses: addresses, port: 7777,
            fingerprint: "AB\(id)", clientID: "client-\(id)"
        )
    }

    @Test("Two Macs coexist and forgetting one keeps the other and its certificate", .enabled(if: listsPairedHosts, "paired Macs are listed on Apple platforms only"))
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

    func rediscoverableRecord() -> PairedHostRecord {
        PairedHostRecord(
            daemonID: "studio-id", name: "Studio", addresses: ["10.0.0.1"], port: 7777,
            fingerprint: String(repeating: "0123456789abcdef", count: 4), clientID: "studio-client"
        )
    }

    @Test("The change stream yields the current list, then each change", .enabled(if: listsPairedHosts, "paired Macs are listed on Apple platforms only"))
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

    @Test("The local host is always listed first, and cannot be forgotten", .enabled(if: listsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func localAlwaysListed() async throws {
        let directory = HostDirectory(store: InMemoryHostStore(), local: .local(name: "This Mac"))
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID])
        try await directory.add(record("a", name: "Studio"))
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID, "a"])
        try await directory.forget(id: TrailHost.localID)
        try await directory.forget(id: "a")
        #expect(try await directory.hosts().map(\.id) == [TrailHost.localID])
    }

    @Test("A process without a local host lists only paired Macs", .enabled(if: listsPairedHosts, "paired Macs are listed on Apple platforms only"))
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
