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

    @Test("Two clients keep independent defaults through overrides and disconnection")
    func clientDefaults() async throws {
        let a = try Self.device(nativeID: "a", name: "First")
        let b = try Self.device(nativeID: "b", name: "Second")
        let probe = ResidentCatalogDiscoveryProbe(snapshot: .init(devices: [a], diagnostics: []))
        let catalog = DeviceCatalog(discover: { await probe.discover() })
        let first = "@session:cli-first:@started"
        let second = "@session:mcp-second:Second"
        #expect(try await catalog.resolve(first) == a)
        await probe.replaceDevices([a, b])
        await catalog.invalidate()
        #expect(try await catalog.resolve(second) == b)
        do {
            _ = try await catalog.resolve("@session:third:@started")
            Issue.record("A new task needs an unambiguous default")
        } catch let error as TrailError {
            #expect(error.code == .deviceAmbiguous)
        }
        #expect(try await catalog.resolve(first) == a)
        #expect(try await catalog.resolve(b.deviceID.rawValue) == b)
        #expect(try await catalog.resolve(first) == a)
        await probe.replaceDevices([b])
        await catalog.invalidate()
        do {
            _ = try await catalog.resolve(first)
            Issue.record("The client followed the remaining device.")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
            #expect(error.details.contains(.init(key: "deviceId", value: a.deviceID.rawValue)))
        }
        #expect(try await catalog.resolve(second) == b)
        await probe.replaceDevices([a, b])
        await catalog.invalidate()
        #expect(try await catalog.resolve(first) == a)
    }

    @Test("A replacement with the same name and platform cannot inherit a binding")
    func replacedDevice() async throws {
        let original = try Self.device(nativeID: "a", name: "Phone")
        let replacement = try Self.device(nativeID: "b", name: "Phone")
        let probe = ResidentCatalogDiscoveryProbe(snapshot: .init(devices: [], diagnostics: []))
        let catalog = DeviceCatalog(discover: { await probe.discover() })
        await #expect(throws: TrailError.self) {
            _ = try await catalog.resolve("@session:one:@started")
        }
        let defaults = ["@session:one:@started", "@session:two:Phone", "@session:three:ios"]
        await probe.replaceDevices([original])
        await catalog.invalidate()
        for selector in defaults {
            #expect(try await catalog.resolve(selector) == original)
        }
        await probe.replaceDevices([replacement])
        await catalog.invalidate()
        for selector in defaults {
            do {
                _ = try await catalog.resolve(selector)
                Issue.record("A replacement inherited the binding")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotFound)
            }
        }
        #expect(try await catalog.resolve("Phone") == replacement)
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
    private var snapshot: DeviceDiscoverySnapshot

    func replaceDevices(_ devices: [DeviceDescriptor]) {
        snapshot = .init(devices: devices, diagnostics: [])
    }
    private(set) var count = 0

    init(snapshot: DeviceDiscoverySnapshot) {
        self.snapshot = snapshot
    }

    func discover() async -> DeviceDiscoverySnapshot {
        count += 1
        return snapshot
    }
}
