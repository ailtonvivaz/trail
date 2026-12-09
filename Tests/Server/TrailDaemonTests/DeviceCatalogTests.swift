import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Resident device catalog")
struct DeviceCatalogTests {
    @Test("Concurrent callers share one physical discovery and explicit listing refreshes")
    func singleFlightAndExplicitRefresh() async throws {
        let device = try Self.device(nativeID: "one", name: "iPhone 17")
        let snapshot = DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
        let gate = FakeStageBarrier(open: false)
        let probe = CatalogDiscoveryProbe(snapshot: snapshot, gate: gate)
        let catalog = DeviceCatalog(
            discover: { await probe.discover() }
        )

        let first = Task { await catalog.snapshot() }
        await gate.waitForArrivals(1)
        let second = Task { await catalog.snapshot() }
        await Task.yield()
        #expect(await probe.count == 1)
        await gate.open()
        #expect(await first.value == snapshot)
        #expect(await second.value == snapshot)
        #expect(await catalog.discoveryCount() == 1)

        _ = await catalog.snapshot()
        #expect(await catalog.discoveryCount() == 1)
        _ = await catalog.snapshot(forceRefresh: true)
        #expect(await catalog.discoveryCount() == 2)
        await catalog.invalidate()
        _ = await catalog.snapshot()
        #expect(await catalog.discoveryCount() == 3)
    }

    @Test("Invalidation never hands a waiting caller a cancelled, empty discovery")
    func invalidationKeepsInFlightAnswer() async throws {
        let device = try Self.device(nativeID: "one", name: "iPhone Duo")
        let snapshot = DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
        let gate = FakeStageBarrier(open: false)
        let probe = CatalogDiscoveryProbe(snapshot: snapshot, gate: gate)
        let catalog = DeviceCatalog(discover: { await probe.discover() })

        // Two device starts finish together: each invalidates, then lists.
        await catalog.invalidate()
        let first = Task { await catalog.snapshot(forceRefresh: true) }
        await gate.waitForArrivals(1)
        await catalog.invalidate()
        let second = Task { await catalog.snapshot(forceRefresh: true) }
        await gate.waitForArrivals(2)
        await gate.open()

        #expect(await first.value == snapshot)
        #expect(await second.value == snapshot)
    }

    @Test("Canonical, short, name, platform, and automatic selectors resolve server-side")
    func selectorForms() async throws {
        let device = try Self.device(nativeID: "only", name: "iPhone 17")
        let snapshot = DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
        let catalog = DeviceCatalog(
            discover: { snapshot }
        )
        let reference = try #require(
            DeviceReferenceCatalog().references(for: [device])[device.deviceID]
        )

        for selector in [
            device.deviceID.rawValue,
            String(reference.prefix(4)),
            device.name,
            DevicePlatform.iOS.rawValue,
            DeviceCatalog.automaticSelector,
        ] {
            #expect(try await catalog.resolve(selector) == device)
        }
    }

    @Test("Known devices remain resident and resolve without rediscovery")
    func residentHotPath() async throws {
        let device = try Self.device(nativeID: "hot", name: "iPhone Hot")
        let snapshot = DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
        let probe = ResidentCatalogDiscoveryProbe(snapshot: snapshot)
        let catalog = DeviceCatalog(
            discover: { await probe.discover() }
        )

        _ = await catalog.snapshot()

        for _ in 0..<100 {
            #expect(try await catalog.resolve(device.deviceID.rawValue) == device)
        }
        #expect(await probe.count == 1)
        #expect(await catalog.discoveryCount() == 1)
    }

    private static func device(nativeID: String, name: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: name,
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
    }
}

private actor CatalogDiscoveryProbe {
    private let snapshot: DeviceDiscoverySnapshot
    private let gate: FakeStageBarrier
    private(set) var count = 0

    init(snapshot: DeviceDiscoverySnapshot, gate: FakeStageBarrier) {
        self.snapshot = snapshot
        self.gate = gate
    }

    /// Like real discovery, a cancelled read comes back without its devices.
    func discover() async -> DeviceDiscoverySnapshot {
        count += 1
        await gate.arriveAndWait()
        guard !Task.isCancelled else { return DeviceDiscoverySnapshot(devices: [], diagnostics: []) }
        return snapshot
    }
}

private actor ResidentCatalogDiscoveryProbe {
    private let snapshot: DeviceDiscoverySnapshot
    private(set) var count = 0

    init(snapshot: DeviceDiscoverySnapshot) {
        self.snapshot = snapshot
    }

    func discover() async -> DeviceDiscoverySnapshot {
        count += 1
        return snapshot
    }
}
