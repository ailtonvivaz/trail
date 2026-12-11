// Paired Macs are listed where the remote-access client exists (Apple platforms, `Security`):
// off them `HostDirectory` lists only the local host, by design.
#if canImport(Security)
    private let catalogListsPairedHosts = true
#else
    private let catalogListsPairedHosts = false
#endif

import Foundation
import Testing
@testable import TrailClient

@Suite("HostedCatalog")
struct HostedCatalogTests {
    private func record(_ id: String, name: String) -> PairedHostRecord {
        PairedHostRecord(daemonID: id, name: name, addresses: ["10.0.0.1"], port: 7777, fingerprint: "ab", clientID: "c")
    }

    private func descriptor(_ id: String, name: String) -> DeviceDescriptor {
        DeviceDescriptor(
            deviceID: id, reference: id, platform: .android, environment: .emulator, name: name, runtime: "34",
            observedState: .started, bootIdentity: nil, sessionReadiness: .ready, diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )
    }

    private func list(_ descriptors: [DeviceDescriptor]) -> DeviceList {
        DeviceList(
            devices: descriptors, diagnostics: [],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "t")
        )
    }

    private let connected = HostConnectionState.connected(protocolVersion: .current)

    @Test("Two hosts with a device of the same native id do not collide", .enabled(if: catalogListsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func sameNativeIDDoesNotCollide() async throws {
        let fakes = FakeSources()
        let directory = HostDirectory(
            store: InMemoryHostStore(records: [record("a", name: "Studio"), record("b", name: "Laptop")])
        )
        let catalog = HostedCatalog(directory: directory, makeSource: fakes.make)
        await catalog.start()
        try await fakes.waitForHosts(2)
        fakes.source("a").state(connected)
        fakes.source("b").state(connected)
        fakes.source("a").devices(list([descriptor("pixel", name: "Pixel on Studio")]))
        fakes.source("b").devices(list([descriptor("pixel", name: "Pixel on Laptop")]))

        let snapshot = try await wait(catalog) { $0.devices.count == 2 }
        let ids = snapshot.devices.map(\.id)
        #expect(Set(ids).count == 2)
        #expect(ids == [HostedDeviceID(hostID: "b", deviceID: "pixel"), HostedDeviceID(hostID: "a", deviceID: "pixel")])
        #expect(snapshot.devices.map(\.descriptor.name) == ["Pixel on Laptop", "Pixel on Studio"])
        await catalog.stop()
    }

    @Test("A host that drops keeps its devices marked unavailable; the other host is untouched", .enabled(if: catalogListsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func dropMarksOnlyThatHost() async throws {
        let fakes = FakeSources()
        let directory = HostDirectory(
            store: InMemoryHostStore(records: [record("a", name: "Studio"), record("b", name: "Laptop")])
        )
        let catalog = HostedCatalog(directory: directory, makeSource: fakes.make)
        await catalog.start()
        try await fakes.waitForHosts(2)
        for id in ["a", "b"] {
            fakes.source(id).state(connected)
            fakes.source(id).devices(list([descriptor("d-\(id)", name: id)]))
        }
        _ = try await wait(catalog) { $0.devices.count == 2 && $0.devices.allSatisfy(\.isAvailable) }

        let down = TrailClientError(code: .daemonUnavailable, message: "down")
        fakes.source("a").state(.unreachable(down))
        let snapshot = try await wait(catalog) { $0.devices.contains { !$0.isAvailable } }
        let byHost = Dictionary(uniqueKeysWithValues: snapshot.devices.map { ($0.id.hostID, $0) })
        #expect(byHost["a"]?.isAvailable == false)
        #expect(byHost["a"]?.hostState == .unreachable(down))
        #expect(byHost["b"]?.isAvailable == true)

        // Revoked is marked the same way.
        fakes.source("a").state(.revoked)
        let revoked = try await wait(catalog) { $0.hosts.first { $0.id == "a" }?.state == .revoked }
        #expect(revoked.devices.count == 2)

        // Back up: its devices become available again.
        fakes.source("a").state(connected)
        _ = try await wait(catalog) { $0.devices.allSatisfy(\.isAvailable) }
        await catalog.stop()
    }

    @Test("A host added to the directory appears and, once forgotten, takes its devices with it", .enabled(if: catalogListsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func followsDirectory() async throws {
        let fakes = FakeSources()
        let directory = HostDirectory(store: InMemoryHostStore(), local: .local(name: "This Mac"))
        let catalog = HostedCatalog(directory: directory, makeSource: fakes.make)
        await catalog.start()
        try await fakes.waitForHosts(1)
        fakes.source(TrailHost.localID).state(connected)
        fakes.source(TrailHost.localID).devices(list([descriptor("sim", name: "Simulator")]))
        _ = try await wait(catalog) { $0.devices.count == 1 }

        try await directory.add(record("a", name: "Studio"))
        try await fakes.waitForHosts(2)
        fakes.source("a").state(connected)
        fakes.source("a").devices(list([descriptor("pixel", name: "Pixel")]))
        let both = try await wait(catalog) { $0.devices.count == 2 }
        #expect(both.hosts.map(\.id) == [TrailHost.localID, "a"])
        #expect(both.devices.map(\.id.hostID) == [TrailHost.localID, "a"])

        try await directory.forget(id: "a")
        let after = try await wait(catalog) { $0.hosts.count == 1 }
        #expect(after.devices.map(\.id.hostID) == [TrailHost.localID])
        #expect(fakes.source("a").stopped)
        await catalog.stop()
    }

    @Test("Pairing again a Mac that revoked this device replaces its connection; a renewal does not", .enabled(if: catalogListsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func rePairingReplacesRevokedConnection() async throws {
        let fakes = FakeSources()
        let store = InMemoryHostStore(records: [record("a", name: "Studio")])
        let directory = HostDirectory(store: store)
        let catalog = HostedCatalog(directory: directory, makeSource: fakes.make)
        await catalog.start()
        try await fakes.waitForHosts(1)
        let first = fakes.source("a")
        first.state(connected)
        _ = try await wait(catalog) { $0.hosts.first?.state == connected }

        // A certificate renewal rewrites the record but the connection that works stays.
        try await directory.storeCertificate(Data([1]), id: "a", renewedAt: Date(), expiresAt: nil)
        try await directory.update(id: "a") { $0.name = "Studio Mac" }
        _ = try await wait(catalog) { $0.hosts.first?.host.name == "Studio Mac" }
        #expect(!first.stopped)

        first.state(.revoked)
        _ = try await wait(catalog) { $0.hosts.first?.state == .revoked }
        try await directory.add(record("a", name: "Studio Mac"))
        _ = try await wait(catalog) { $0.hosts.first?.state == .connecting }
        #expect(first.stopped)
        await catalog.stop()
    }

    @Test("A host's devices keep the order its daemon gave", .enabled(if: catalogListsPairedHosts, "paired Macs are listed on Apple platforms only"))
    func deviceOrderIsTheDaemons() async throws {
        let fakes = FakeSources()
        let directory = HostDirectory(store: InMemoryHostStore(records: [record("a", name: "Studio")]))
        let catalog = HostedCatalog(directory: directory, makeSource: fakes.make)
        await catalog.start()
        try await fakes.waitForHosts(1)
        fakes.source("a").state(connected)
        fakes.source("a").devices(list([descriptor("z", name: "Z"), descriptor("a", name: "A")]))
        let snapshot = try await wait(catalog) { $0.devices.count == 2 }
        #expect(snapshot.devices.map(\.id.deviceID) == ["z", "a"])
        await catalog.stop()
    }

    @Test("HostedDeviceID round-trips through its string form and Codable, even with slashes")
    func hostedDeviceIDRoundTrip() throws {
        let id = HostedDeviceID(hostID: "mac/one", deviceID: "Pixel 7 API 34")
        #expect(HostedDeviceID(stringValue: id.stringValue) == id)
        #expect(id.stringValue.split(separator: "/").count == 2)
        let data = try JSONEncoder().encode([id])
        #expect(try JSONDecoder().decode([HostedDeviceID].self, from: data) == [id])
        #expect(HostedDeviceID(stringValue: "no-separator") == nil)
        #expect(HostedDeviceID(stringValue: "a/b/c") == nil)
    }

    // MARK: - Helpers

    /// Waits for a snapshot matching `condition`. The 5 s race only turns a bug into a failure
    /// instead of a hang; the catalog itself has no timer.
    private func wait(
        _ catalog: HostedCatalog,
        _ condition: @escaping @Sendable (HostedCatalogSnapshot) -> Bool
    ) async throws -> HostedCatalogSnapshot {
        try await withThrowingTaskGroup(of: HostedCatalogSnapshot?.self) { group in
            group.addTask {
                for await snapshot in await catalog.changes() where condition(snapshot) { return snapshot }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            guard let first else {
                Issue.record("Catalog never reached the expected state.")
                throw CancellationError()
            }
            return first
        }
    }
}

// MARK: - Fakes

private final class FakeSource: @unchecked Sendable {
    let stateStream: AsyncStream<HostConnectionState>
    private let stateContinuation: AsyncStream<HostConnectionState>.Continuation
    let deviceStream: AsyncThrowingStream<DeviceList, any Error>
    private let deviceContinuation: AsyncThrowingStream<DeviceList, any Error>.Continuation
    private let lock = NSLock()
    private var didStop = false

    init() {
        (stateStream, stateContinuation) = AsyncStream.makeStream(of: HostConnectionState.self)
        (deviceStream, deviceContinuation) = AsyncThrowingStream.makeStream(of: DeviceList.self)
    }

    var stopped: Bool { lock.withLock { didStop } }
    func markStopped() { lock.withLock { didStop = true } }
    func state(_ state: HostConnectionState) { stateContinuation.yield(state) }
    func devices(_ list: DeviceList) { deviceContinuation.yield(list) }

    var source: HostSource {
        HostSource(
            start: {},
            stop: { self.markStopped() },
            states: { self.stateStream },
            devices: { self.deviceStream }
        )
    }
}

private final class FakeSources: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [String: FakeSource] = [:]

    var make: @Sendable (TrailHost) -> HostSource {
        { host in
            let fake = FakeSource()
            self.lock.withLock { self.sources[host.id] = fake }
            return fake.source
        }
    }

    func source(_ id: String) -> FakeSource { lock.withLock { sources[id]! } }
    private var count: Int { lock.withLock { sources.count } }

    func waitForHosts(_ expected: Int) async throws {
        for _ in 0..<2500 {
            if count >= expected { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("Hosts were not created.")
    }
}
