import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Known physical devices in the daemon", .timeLimit(.minutes(1)))
struct KnownDeviceTests {
    // MARK: - Fixtures

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-known-devices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func phone(_ id: String = "iphone-1", name: String = "Test iPhone") throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: id),
            platform: .iOS,
            environment: .physical,
            name: name,
            runtime: "iOS 27.1",
            observedState: .started,
            bootIdentity: "boot-\(id)",
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: 1
        )
    }

    private static func simulator() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim-1"),
            platform: .iOS,
            environment: .simulator,
            name: "Test Sim",
            runtime: "iOS 27.0",
            observedState: .started,
            bootIdentity: "boot-sim",
            observedMonotonicNanoseconds: 1
        )
    }

    private struct Rig {
        let service: DaemonRuntimeService
        let physical: FakeSessionAdapter
        let virtual: FakeSessionAdapter
    }

    private static func rig(
        store: any KnownDeviceStore,
        physical: [DeviceDescriptor],
        virtual: [DeviceDescriptor] = []
    ) throws -> Rig {
        let physicalAdapter = FakeSessionAdapter(
            adapterID: "fake-ios-device",
            namespace: .iOSDevice,
            devices: physical
        )
        let virtualAdapter = FakeSessionAdapter(devices: virtual)
        let service = try DaemonRuntimeService(
            daemonBootID: "daemon-known-\(UUID().uuidString)",
            adapters: [physicalAdapter, virtualAdapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
            knownDevices: store
        )
        return Rig(service: service, physical: physicalAdapter, virtual: virtualAdapter)
    }

    // MARK: - Store

    @Test("The store round-trips its records and writes under devices/known-devices.json")
    func storeRoundTrip() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileKnownDeviceStore(dataDirectory: directory)
        #expect(await store.load().isEmpty)

        let record = KnownDevice(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "abc"),
            platform: .iOS,
            name: "Phone",
            runtime: "iOS 27",
            hardwareModel: "iPhone18,1",
            firstSeenMilliseconds: 1,
            lastSeenMilliseconds: 2,
            lastTransport: .usb
        )
        try await store.save([record])
        #expect(await store.load() == [record])
        let file = directory.appendingPathComponent("devices/known-devices.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        // An atomic write leaves no sibling temp file behind.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(siblings == ["known-devices.json"])
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\"devices\""))
        #expect(!text.contains("version"))
    }

    @Test("An unreadable file is empty, and the next save replaces it")
    func storeCorruptFile() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("devices/known-devices.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)

        let store = FileKnownDeviceStore(dataDirectory: directory)
        #expect(await store.load().isEmpty)

        let record = KnownDevice(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "abc"),
            platform: .iOS,
            name: "Phone",
            runtime: "iOS 27",
            firstSeenMilliseconds: 1,
            lastSeenMilliseconds: 1
        )
        try await store.save([record])
        #expect(await store.load() == [record])
    }

    // MARK: - Tracker concurrency

    /// A store whose next save can be held until released; it records every save in order.
    private actor GatedStore: KnownDeviceStore {
        private(set) var saves: [[DeviceID]] = []
        private(set) var maximumConcurrentSaves = 0
        private(set) var holding = false
        private var armed = false
        private var concurrent = 0
        private var gate: CheckedContinuation<Void, Never>?

        func load() async -> [KnownDevice] { [] }

        func save(_ devices: [KnownDevice]) async throws {
            concurrent += 1
            maximumConcurrentSaves = max(maximumConcurrentSaves, concurrent)
            if armed {
                armed = false
                holding = true
                await withCheckedContinuation { gate = $0 }
                holding = false
            }
            saves.append(devices.map(\.deviceID))
            concurrent -= 1
        }

        func armNextSave() { armed = true }

        func release() {
            gate?.resume()
            gate = nil
        }
    }

    private actor PresentDevices {
        private var devices: [DeviceDescriptor] = []
        func set(_ devices: [DeviceDescriptor]) { self.devices = devices }
        func snapshot() -> DeviceDiscoverySnapshot {
            DeviceDiscoverySnapshot(devices: devices, diagnostics: [])
        }
    }

    @Test("A forgotten device is not written back by a discovery that overlaps the forget")
    func forgetIsNotRevivedByConcurrentSnapshot() async throws {
        let phone = try Self.phone("iphone-a")
        let other = try Self.phone("iphone-b")
        let store = GatedStore()
        let present = PresentDevices()
        let tracker = KnownDeviceTracker(discover: { await present.snapshot() }, store: store)

        await present.set([phone])
        _ = await tracker.snapshot()
        #expect(await store.saves == [[phone.deviceID]])

        // Forget A, its save held in the store; meanwhile a discovery finds B.
        await store.armNextSave()
        let forgetting = Task { try await tracker.forget(phone.deviceID) }
        while !(await store.holding) { await Task.yield() }
        await present.set([other])
        let discovering = Task { await tracker.snapshot() }
        // Give the discovery every chance to reach the store while the forget save is held.
        for _ in 0 ..< 50 { await Task.yield() }
        await store.release()

        #expect(try await forgetting.value)
        _ = await discovering.value
        #expect(await store.saves == [[phone.deviceID], [], [other.deviceID]])
        #expect(await store.maximumConcurrentSaves == 1)
        #expect(await tracker.isKnown(phone.deviceID) == false)
    }

    // MARK: - Catalog

    @Test("A physical device that leaves stays listed disconnected, and survives a daemon restart")
    func staysListedAcrossRestart() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try Self.phone()
        let first = try Self.rig(
            store: FileKnownDeviceStore(dataDirectory: directory),
            physical: [phone],
            virtual: [try Self.simulator()]
        )

        let connected = await first.service.discoverDevices()
        let listed = try #require(connected.devices.first { $0.deviceID == phone.deviceID })
        #expect(listed.presence == .connected)
        #expect(listed.isKnown)

        await first.physical.setDevices([])
        let gone = await first.service.discoverDevices()
        let unplugged = try #require(gone.devices.first { $0.deviceID == phone.deviceID })
        #expect(unplugged.presence == .disconnected)
        #expect(unplugged.observedState == .unavailable)
        #expect(unplugged.diagnostic?.code == "device_disconnected")
        #expect(unplugged.name == "Test iPhone")
        #expect(unplugged.lastSeenMilliseconds != nil)
        #expect(gone.devices.contains { $0.environment == .simulator })

        // A new daemon on the same data folder, the device still unplugged.
        let second = try Self.rig(
            store: FileKnownDeviceStore(dataDirectory: directory),
            physical: [],
            virtual: [try Self.simulator()]
        )
        let restarted = await second.service.discoverDevices()
        let remembered = try #require(restarted.devices.first { $0.deviceID == phone.deviceID })
        #expect(remembered.presence == .disconnected)
        #expect(remembered.lastSeenMilliseconds == unplugged.lastSeenMilliseconds)
    }

    @Test("A selector that resolves to a disconnected device fails device_not_ready with reason=disconnected")
    func disconnectedSelectorGuard() async throws {
        let phone = try Self.phone()
        let rig = try Self.rig(store: InMemoryKnownDeviceStore(), physical: [phone])
        _ = await rig.service.discoverDevices()
        await rig.physical.setDevices([])
        _ = await rig.service.discoverDevices()

        for scope in [DeviceSelectionScope.started, .discovered] {
            do {
                _ = try await rig.service.resolveDeviceSelector(phone.deviceID.rawValue, scope: scope)
                Issue.record("Expected device_not_ready for scope \(scope)")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotReady)
                #expect(error.details.contains { $0.key == "reason" && $0.value == "disconnected" })
            }
        }
        // Forgetting is the one operation that still finds it.
        #expect(try await rig.service.resolveKnownDeviceSelector(phone.deviceID.rawValue) == phone.deviceID)
        // A name selector in the started scope matches nothing: the device is not started.
        await #expect(throws: TrailError.self) {
            _ = try await rig.service.resolveDeviceSelector("Test iPhone", scope: .started)
        }
    }

    @Test("An untrusted device keeps its remembered name instead of the UDID, in the list and the record")
    func untrustedKeepsRememberedName() throws {
        let udid = "00008130-001A2B3C4D5E6F78"
        let remembered = KnownDevice(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: udid),
            platform: .iOS,
            name: "iPhone Teste",
            runtime: "iOS 27.2",
            firstSeenMilliseconds: 1,
            lastSeenMilliseconds: 1
        )
        let untrusted = try DeviceDescriptor(
            deviceID: remembered.deviceID,
            platform: .iOS,
            environment: .physical,
            name: udid,
            runtime: "iOS",
            observedState: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic(),
            physicalConnection: PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "unknown"),
            observedMonotonicNanoseconds: 1
        )
        let merged = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [untrusted], diagnostics: []),
            known: [remembered],
            nowMilliseconds: 2
        )
        #expect(merged.snapshot.devices.first?.name == "iPhone Teste")
        #expect(merged.known.first?.name == "iPhone Teste")
        // Never seen before: nothing to remember, the identifier stays.
        let first = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [untrusted], diagnostics: []),
            known: [],
            nowMilliseconds: 2
        )
        #expect(first.snapshot.devices.first?.name == udid)
    }

    @Test("A disconnected device is not an available device for host readiness")
    func readinessIgnoresDisconnected() throws {
        let gone = try #require(
            KnownDeviceMerge.merge(
                present: DeviceDiscoverySnapshot(devices: [], diagnostics: []),
                known: [
                    KnownDevice(
                        deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "gone"),
                        platform: .iOS,
                        name: "Gone",
                        runtime: "iOS 27",
                        firstSeenMilliseconds: 1,
                        lastSeenMilliseconds: 1
                    ),
                ],
                nowMilliseconds: 2
            ).snapshot.devices.first
        )
        let probe = try HostReadinessProbe.discovery(
            adapterID: "ios-device",
            namespace: .iOSDevice,
            devices: [gone]
        )
        #expect(probe.availableDeviceCount == 0)
        #expect(probe.status == .blocked)
    }

    // MARK: - Forget

    @Test("Forgetting removes a disconnected device for good and pushes the new list")
    func forgetRemoves() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try Self.phone()
        let rig = try Self.rig(store: FileKnownDeviceStore(dataDirectory: directory), physical: [phone])
        _ = await rig.service.discoverDevices()
        await rig.physical.setDevices([])
        let subscription = await rig.service.openDeviceObservation()
        #expect(subscription.initial.devices.contains { $0.deviceID == phone.deviceID })

        try await rig.service.forgetDevice(deviceID: phone.deviceID)

        var iterator = subscription.updates.makeAsyncIterator()
        let pushed = await iterator.next()
        #expect(pushed?.devices.contains { $0.deviceID == phone.deviceID } == false)
        await subscription.close()
        let after = await rig.service.discoverDevices()
        #expect(!after.devices.contains { $0.deviceID == phone.deviceID })
        #expect(await FileKnownDeviceStore(dataDirectory: directory).load().isEmpty)
    }

    @Test("Forgetting a virtual device is refused; an unlisted one is not found")
    func forgetRefusals() async throws {
        let sim = try Self.simulator()
        let rig = try Self.rig(store: InMemoryKnownDeviceStore(), physical: [], virtual: [sim])
        do {
            try await rig.service.forgetDevice(deviceID: sim.deviceID)
            Issue.record("Expected invalid_argument")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }
        do {
            try await rig.service.forgetDevice(
                deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "never-seen")
            )
            Issue.record("Expected device_not_found")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
        }
    }

    @Test("Forgetting a connected device is refused with invalid_argument and reason=connected")
    func forgetRefusedWhileConnected() async throws {
        let phone = try Self.phone()
        let rig = try Self.rig(store: InMemoryKnownDeviceStore(), physical: [phone])
        _ = await rig.service.discoverDevices()
        do {
            try await rig.service.forgetDevice(deviceID: phone.deviceID)
            Issue.record("Expected invalid_argument")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(error.message == "Only a disconnected device can be forgotten.")
            #expect(error.details.contains { $0.key == "reason" && $0.value == "connected" })
        }
    }

    @Test("Forgetting a device this daemon has a Session on is refused with device_in_use_by_this_trail")
    func forgetRefusedWhileInUse() async throws {
        let phone = try Self.phone()
        let rig = try Self.rig(store: InMemoryKnownDeviceStore(), physical: [phone])
        _ = await rig.service.discoverDevices()
        _ = try await rig.service.probeSession(
            deviceID: phone.deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "forget-in-use",
                operation: "probe",
                correlationID: "forget-in-use"
            )
        )
        do {
            try await rig.service.forgetDevice(deviceID: phone.deviceID)
            Issue.record("Expected device_in_use_by_this_trail")
        } catch let error as TrailError {
            #expect(error.code == .deviceInUseByThisTrail)
        }
    }

    // MARK: - Observation and wire

    @Test("Presence, memory and last seen are part of what the observation compares")
    func observationSeesPresence() throws {
        typealias Source = DaemonDeviceObservationSource
        let connected = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [try Self.phone()], diagnostics: []),
            known: [],
            nowMilliseconds: 10
        )
        let gone = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [], diagnostics: []),
            known: connected.known,
            previouslyPresent: [try Self.phone().deviceID],
            nowMilliseconds: 20
        )
        let later = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [], diagnostics: []),
            known: [
                KnownDevice(
                    deviceID: connected.known[0].deviceID,
                    platform: .iOS,
                    name: connected.known[0].name,
                    runtime: connected.known[0].runtime,
                    hardwareModel: connected.known[0].hardwareModel,
                    firstSeenMilliseconds: 10,
                    lastSeenMilliseconds: 99,
                    lastTransport: .usb
                ),
            ],
            nowMilliseconds: 100
        )
        #expect(Source.observable(connected.snapshot) != Source.observable(gone.snapshot))
        #expect(Source.observable(gone.snapshot) != Source.observable(later.snapshot))
    }

    @Test("The list carries the known fields and the disconnected device")
    func wireGating() throws {
        let sim = try Self.simulator()
        let connected = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [sim, try Self.phone()], diagnostics: []),
            known: [],
            nowMilliseconds: 10
        )
        let gone = KnownDeviceMerge.merge(
            present: DeviceDiscoverySnapshot(devices: [sim], diagnostics: []),
            known: connected.known,
            previouslyPresent: [try Self.phone().deviceID],
            nowMilliseconds: 20
        )
        let phoneID = try Self.phone().deviceID

        let current = try DaemonWireMapper.deviceList(
            gone.snapshot,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        let wire = try #require(current.devices.first { $0.deviceId == phoneID.rawValue })
        #expect(wire.presence == .disconnected)
        #expect(wire.known == true)
        #expect(wire.lastSeenMilliseconds == 20)
        #expect(wire.lastTransport == .usb)
        #expect(wire.displayState == .disconnected)
        #expect(wire.physicalConnection == nil)
        let wireSim = try #require(current.devices.first { $0.deviceId == sim.deviceID.rawValue })
        #expect(wireSim.displayState == .on)
        #expect(wireSim.presence == nil)
        #expect(wireSim.known == true)

        let holder = DeviceHolder(
            processID: 1,
            dataHome: "/h",
            executable: nil,
            buildIdentity: nil,
            sinceMilliseconds: 1
        )
        let held = try DaemonWireMapper.deviceList(
            connected.snapshot,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1),
            holders: [phoneID: holder]
        )
        #expect(held.devices.first { $0.deviceId == phoneID.rawValue }?.displayState == .inUseByOtherTrail)
    }

    @Test("A device being stopped lists as stopping, and the set announces its changes")
    func stoppingDisplayState() async throws {
        let booting = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim-2"),
            platform: .iOS,
            environment: .simulator,
            name: "Going down",
            runtime: "iOS 27.0",
            observedState: .transitioning,
            observedMonotonicNanoseconds: 1
        )
        let snapshot = DeviceDiscoverySnapshot(devices: [booting], diagnostics: [])
        let version = ProtocolVersion(major: 0, minor: 1)
        let idle = try DaemonWireMapper.deviceList(snapshot, correlationID: "c", protocolVersion: version)
        #expect(idle.devices[0].displayState == .starting)
        let stopping = try DaemonWireMapper.deviceList(
            snapshot,
            correlationID: "c",
            protocolVersion: version,
            stopping: [booting.deviceID]
        )
        #expect(stopping.devices[0].displayState == .stopping)

        let set = StoppingDevices()
        var changes = set.changes().makeAsyncIterator()
        set.begin(booting.deviceID)
        #expect(set.ids == [booting.deviceID])
        await changes.next()
        set.end(booting.deviceID)
        #expect(set.ids.isEmpty)
        await changes.next()

        // Overlapping stops of one device: it stays stopping until the last one ends.
        set.begin(booting.deviceID)
        set.begin(booting.deviceID)
        set.end(booting.deviceID)
        #expect(set.ids == [booting.deviceID])
        set.end(booting.deviceID)
        #expect(set.ids.isEmpty)
        // An unmatched end changes nothing.
        set.end(booting.deviceID)
        #expect(set.ids.isEmpty)
    }

    @Test("The forget route forgets a disconnected device and answers its id")
    func forgetRoute() async throws {
        let phone = try Self.phone()
        let rig = try Self.rig(store: InMemoryKnownDeviceStore(), physical: [phone])
        let application = DaemonApplication(runtimeService: rig.service)
        let handler = DaemonOpenAPIHandler(application: application)
        _ = await rig.service.discoverDevices()
        await rig.physical.setDevices([])
        _ = await rig.service.discoverDevices()

        let forgotten = try await handler.forgetDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: phone.deviceID.rawValue))
        ))
        guard case let .ok(ok) = forgotten else {
            Issue.record("Expected the device to be forgotten")
            return
        }
        #expect(try ok.body.json.deviceId == phone.deviceID.rawValue)
        #expect(!(await rig.service.discoverDevices()).devices.contains { $0.deviceID == phone.deviceID })

        let again = try await handler.forgetDevice(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: phone.deviceID.rawValue))
        ))
        guard case let .default(_, missing) = again else {
            Issue.record("Expected device_not_found")
            return
        }
        #expect(try missing.body.json.error.code == .deviceNotFound)
        _ = await (await application.beginShutdown()).value
    }
}
