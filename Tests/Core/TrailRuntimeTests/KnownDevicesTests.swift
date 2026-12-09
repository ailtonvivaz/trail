import Foundation
import Testing
@testable import TrailRuntime

struct KnownDevicesTests {
    // MARK: - Fixtures

    private static func connection(
        _ transport: DeviceTransport = .usb,
        model: String = "iPhone18,1"
    ) throws -> PhysicalDeviceConnection {
        try PhysicalDeviceConnection(transports: [transport], activeTransport: transport, hardwareModel: model)
    }

    private static func physical(
        _ id: String = "iphone-1",
        name: String = "Test iPhone",
        runtime: String = "iOS 27.1",
        transport: DeviceTransport = .usb,
        diagnostic: SafeDiagnostic? = nil,
        manufacturer: String? = nil
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: id),
            platform: .iOS,
            environment: .physical,
            name: name,
            runtime: runtime,
            manufacturer: manufacturer,
            observedState: diagnostic == nil ? .started : .unavailable,
            diagnostic: diagnostic,
            physicalConnection: connection(transport),
            observedMonotonicNanoseconds: 1
        )
    }

    private static func simulator(started: Bool = true) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM-1"),
            platform: .iOS,
            environment: .simulator,
            name: "Test Sim",
            runtime: "iOS 27.0",
            observedState: started ? .started : .stopped,
            observedMonotonicNanoseconds: 1
        )
    }

    private static func snapshot(_ devices: [DeviceDescriptor]) -> DeviceDiscoverySnapshot {
        DeviceDiscoverySnapshot(devices: devices, diagnostics: [])
    }

    private static func present(_ snapshot: DeviceDiscoverySnapshot) -> Set<DeviceID> {
        Set(snapshot.devices.filter { $0.presence == .connected }.map(\.deviceID))
    }

    // MARK: - Model name

    @Test("The model name is remembered: an unplugged device still shows it, and an unnamed sighting keeps it")
    func modelNameRemembered() throws {
        let named = try Self.physical().withModelName("iPhone 17 Pro")
        let first = KnownDeviceMerge.merge(present: Self.snapshot([named]), known: [], nowMilliseconds: 1_000)
        #expect(first.known.first?.modelName == "iPhone 17 Pro")
        #expect(first.snapshot.devices.first?.modelName == "iPhone 17 Pro")

        // Lockdown not read this time: the device comes without a name, the record keeps it.
        let unnamed = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            nowMilliseconds: 2_000
        )
        #expect(unnamed.snapshot.devices.first?.modelName == "iPhone 17 Pro")

        let gone = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: unnamed.known,
            previouslyPresent: Self.present(unnamed.snapshot),
            nowMilliseconds: 3_000
        )
        let disconnected = try #require(gone.snapshot.devices.first)
        #expect(disconnected.presence == .disconnected)
        #expect(disconnected.modelName == "iPhone 17 Pro")
    }

    @Test("The manufacturer is remembered like the model name: unplugged or unread, it stays")
    func manufacturerRemembered() throws {
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical(manufacturer: "samsung")]), known: [], nowMilliseconds: 1_000)
        #expect(first.known.first?.manufacturer == "samsung")
        #expect(first.snapshot.devices.first?.manufacturer == "samsung")

        let unread = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]), known: first.known, nowMilliseconds: 2_000)
        #expect(unread.snapshot.devices.first?.manufacturer == "samsung")

        let gone = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: unread.known,
            previouslyPresent: Self.present(unread.snapshot),
            nowMilliseconds: 3_000
        )
        #expect(gone.snapshot.devices.first?.presence == .disconnected)
        #expect(gone.snapshot.devices.first?.manufacturer == "samsung")
    }

    @Test("A remembered device that is gone carries the adapter's explanation, still as device_disconnected")
    func disconnectionExplanation() throws {
        let phone = try Self.physical()
        let first = KnownDeviceMerge.merge(present: Self.snapshot([phone]), known: [], nowMilliseconds: 1_000)
        let why = SafeDiagnostic(
            code: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue,
            message: "The iPhone is asleep; wake it or connect the cable.",
            fields: [DiagnosticField(key: "networkLoss", value: "sleepy")]
        )
        let gone = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 2_000,
            disconnectionExplanations: [phone.deviceID: why]
        )
        #expect(gone.snapshot.devices.first?.presence == .disconnected)
        #expect(gone.snapshot.devices.first?.diagnostic == why)
    }

    @Test("withModelName keeps every other field and drops an empty name")
    func withModelName() throws {
        let device = try Self.physical(transport: .network)
        let named = try device.withModelName("iPhone 17 Pro")
        #expect(named.modelName == "iPhone 17 Pro")
        #expect(try named.withModelName(nil) == device)
        #expect(try device.withModelName("").modelName == nil)
    }

    // MARK: - Validation

    @Test("A disconnected physical device needs no connection but must be unavailable and say so")
    func disconnectedValidation() throws {
        let id = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "gone")
        let device = try DeviceDescriptor(
            deviceID: id,
            platform: .iOS,
            environment: .physical,
            name: "Gone",
            runtime: "iOS 27.1",
            observedState: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic(),
            presence: .disconnected,
            observedMonotonicNanoseconds: 1
        )
        #expect(device.physicalConnection == nil)
        #expect(device.presence == .disconnected)

        for bad in [
            (DeviceObservedState.started, PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic()),
            (.stopped, PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic()),
            (.unavailable, PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic()),
        ] {
            #expect(throws: TrailError.self) {
                try DeviceDescriptor(
                    deviceID: id,
                    platform: .iOS,
                    environment: .physical,
                    name: "Gone",
                    runtime: "iOS 27.1",
                    observedState: bad.0,
                    diagnostic: bad.1,
                    presence: .disconnected,
                    observedMonotonicNanoseconds: 1
                )
            }
        }
    }

    @Test("A connected physical device still needs its connection")
    func connectedNeedsConnection() throws {
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "x"),
                platform: .iOS,
                environment: .physical,
                name: "X",
                runtime: "iOS 27.1",
                observedState: .started,
                presence: .connected,
                observedMonotonicNanoseconds: 1
            )
        }
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "x"),
                platform: .iOS,
                environment: .physical,
                name: "X",
                runtime: "iOS 27.1",
                observedState: .started,
                observedMonotonicNanoseconds: 1
            )
        }
    }

    @Test("A physical device from discovery defaults to connected; a virtual one has no presence")
    func presenceDefaults() throws {
        #expect(try Self.physical().presence == .connected)
        #expect(try Self.physical().isKnown == false)
        let sim = try Self.simulator()
        #expect(sim.presence == nil)
        #expect(sim.isKnown)
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "S"),
                platform: .iOS,
                environment: .simulator,
                name: "S",
                runtime: "iOS 27.0",
                observedState: .started,
                presence: .connected,
                observedMonotonicNanoseconds: 1
            )
        }
    }

    // MARK: - Merge

    @Test("A new physical device is recorded and listed as connected and known")
    func mergeNew() throws {
        let result = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical(), try Self.simulator()]),
            known: [],
            nowMilliseconds: 1_000
        )
        #expect(result.changed)
        #expect(result.known.count == 1)
        #expect(result.known[0].firstSeenMilliseconds == 1_000)
        #expect(result.known[0].lastSeenMilliseconds == 1_000)
        #expect(result.known[0].lastTransport == .usb)
        #expect(result.known[0].hardwareModel == "iPhone18,1")
        let phone = try #require(result.snapshot.devices.first { $0.environment == .physical })
        #expect(phone.presence == .connected)
        #expect(phone.isKnown)
        #expect(phone.lastTransport == .usb)
        #expect(phone.lastSeenMilliseconds == nil)
    }

    @Test("A present device that matches its record does not rewrite the file")
    func mergeUnchanged() throws {
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: [],
            nowMilliseconds: 1_000
        )
        let second = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 9_000
        )
        #expect(!second.changed)
        // Seen again: lastSeen advances in memory, the file waits for the throttle.
        #expect(second.known[0].lastSeenMilliseconds == 9_000)
        #expect(second.known[0].firstSeenMilliseconds == 1_000)
    }

    @Test("A present device's lastSeen is written only once the stored one is older than the throttle")
    func mergeLastSeenThrottle() throws {
        let throttle = KnownDeviceMerge.defaultLastSeenWriteThrottleMilliseconds
        #expect(throttle == 600_000)
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: [],
            nowMilliseconds: 1_000
        )
        let early = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 1_000 + throttle - 1
        )
        #expect(!early.changed)
        let late = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 1_000 + throttle
        )
        #expect(late.changed)
        #expect(late.known[0].lastSeenMilliseconds == 1_000 + throttle)
        let custom = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 1_500,
            lastSeenWriteThrottleMilliseconds: 500
        )
        #expect(custom.changed)
    }

    @Test("A device that is absent after a daemon restart keeps the last time it was seen present")
    func mergeLastSeenAcrossRestart() throws {
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: [],
            nowMilliseconds: 1_000
        )
        let seenLater = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 50_000
        )
        // The daemon stops; the device is unplugged; a new daemon finds it absent.
        let restarted = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: seenLater.known,
            nowMilliseconds: 900_000
        )
        #expect(restarted.snapshot.devices[0].lastSeenMilliseconds == 50_000)
    }

    @Test("Changed metadata updates the record and keeps firstSeen")
    func mergeMetadataChange() throws {
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: [],
            nowMilliseconds: 1_000
        )
        let second = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical(name: "Renamed", runtime: "iOS 27.2", transport: .network)]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 5_000
        )
        #expect(second.changed)
        let record = try #require(second.known.first)
        #expect(record.name == "Renamed")
        #expect(record.runtime == "iOS 27.2")
        #expect(record.lastTransport == .network)
        #expect(record.firstSeenMilliseconds == 1_000)
    }

    @Test("A known device that disappears is listed disconnected with its record, and lastSeen is stamped on the way out")
    func mergeDisappears() throws {
        let first = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical(), try Self.simulator()]),
            known: [],
            nowMilliseconds: 1_000
        )
        let gone = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.simulator()]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 7_000
        )
        #expect(gone.changed)
        #expect(gone.known[0].lastSeenMilliseconds == 7_000)
        let phone = try #require(gone.snapshot.devices.first { $0.environment == .physical })
        #expect(phone.presence == .disconnected)
        #expect(phone.observedState == .unavailable)
        #expect(phone.diagnostic?.code == "device_disconnected")
        #expect(phone.name == "Test iPhone")
        #expect(phone.runtime == "iOS 27.1")
        #expect(phone.lastSeenMilliseconds == 7_000)
        #expect(phone.lastTransport == .usb)
        #expect(phone.physicalConnection == nil)
        #expect(phone.isKnown)

        // Still gone on the next discovery: nothing to write, lastSeen does not move.
        let still = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.simulator()]),
            known: gone.known,
            previouslyPresent: Self.present(gone.snapshot),
            nowMilliseconds: 99_000
        )
        #expect(!still.changed)
        #expect(still.known[0].lastSeenMilliseconds == 7_000)
    }

    @Test("A record read at startup, with the device absent, is listed disconnected without a rewrite")
    func mergeRecordAtStartup() throws {
        let record = KnownDevice(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "old"),
            platform: .iOS,
            name: "Old",
            runtime: "iOS 26.4",
            firstSeenMilliseconds: 10,
            lastSeenMilliseconds: 20,
            lastTransport: .network
        )
        let result = KnownDeviceMerge.merge(present: Self.snapshot([]), known: [record], nowMilliseconds: 500)
        #expect(!result.changed)
        #expect(result.snapshot.devices.map(\.presence) == [.disconnected])
        #expect(result.snapshot.devices[0].lastSeenMilliseconds == 20)
    }

    @Test("A device that comes back is connected again")
    func mergeReturns() throws {
        let first = KnownDeviceMerge.merge(present: Self.snapshot([try Self.physical()]), known: [], nowMilliseconds: 1)
        let gone = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: first.known,
            previouslyPresent: Self.present(first.snapshot),
            nowMilliseconds: 2
        )
        let back = KnownDeviceMerge.merge(
            present: Self.snapshot([try Self.physical()]),
            known: gone.known,
            previouslyPresent: [],
            nowMilliseconds: 3
        )
        #expect(!back.changed)
        #expect(back.snapshot.devices.first?.presence == .connected)
    }

    @Test("A virtual device passes through untouched")
    func mergeVirtual() throws {
        let sim = try Self.simulator(started: false)
        let result = KnownDeviceMerge.merge(present: Self.snapshot([sim]), known: [], nowMilliseconds: 1)
        #expect(!result.changed)
        #expect(result.known.isEmpty)
        #expect(result.snapshot.devices == [sim])
        #expect(result.snapshot.devices[0].presence == nil)
    }

    // MARK: - Display state

    @Test("Display state follows the precedence of the design")
    func displayStates() throws {
        let stoppedSim = try Self.simulator(started: false)
        #expect(DeviceDisplayState.derive(stoppedSim, heldByAnotherTrail: false) == .off)
        #expect(DeviceDisplayState.derive(try Self.simulator(), heldByAnotherTrail: false) == .on)
        #expect(DeviceDisplayState.derive(try Self.simulator(), heldByAnotherTrail: true) == .inUseByOtherTrail)

        let booting = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "B"),
            platform: .iOS,
            environment: .simulator,
            name: "B",
            runtime: "iOS 27.0",
            observedState: .transitioning,
            observedMonotonicNanoseconds: 1
        )
        #expect(DeviceDisplayState.derive(booting, heldByAnotherTrail: false) == .starting)
        #expect(DeviceDisplayState.derive(booting, heldByAnotherTrail: false, isStopping: true) == .stopping)
        // A transition beats the holder (rule 1 before rule 5).
        #expect(DeviceDisplayState.derive(booting, heldByAnotherTrail: true) == .starting)

        let connected = try Self.physical()
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false) == .connected)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: true) == .inUseByOtherTrail)
        let untrusted = try Self.physical(diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic())
        #expect(DeviceDisplayState.derive(untrusted, heldByAnotherTrail: false) == .needsAttention)
        // Another Trail's hold shows before the diagnostic (rule 5 before rule 6).
        #expect(DeviceDisplayState.derive(untrusted, heldByAnotherTrail: true) == .inUseByOtherTrail)

        let gone = try #require(
            KnownDeviceMerge.merge(
                present: Self.snapshot([]),
                known: [
                    KnownDevice(
                        deviceID: connected.deviceID,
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
        #expect(DeviceDisplayState.derive(gone, heldByAnotherTrail: false) == .disconnected)
        // Disconnected beats a stale holder (rule 4 before rule 5).
        #expect(DeviceDisplayState.derive(gone, heldByAnotherTrail: true) == .disconnected)
    }

    @Test("Display state reads the use axis in the precedence of the design")
    func displayStatesWithUsage() throws {
        func usage(_ state: DeviceUsageState, requested: Bool = true) -> DeviceUsage {
            DeviceUsage(state: state, requested: requested)
        }
        let connected = try Self.physical()
        // Rows 7–10: opening, reconnecting (device present, Session being brought back), in use,
        // failed, and free when nothing was asked.
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: usage(.opening)) == .opening)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: usage(.reconnecting)) == .reconnecting)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: usage(.inUse)) == .inUse)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: usage(.failed)) == .failed)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: .free) == .connected)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: nil) == .connected)
        // A finite command alone never shows in use.
        let busy = DeviceUsage(state: .free, requested: false, activeOperations: 2)
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: false, usage: busy) == .connected)

        // Another Trail's hold shows before any use state (rule 5 before 7–9).
        #expect(DeviceDisplayState.derive(connected, heldByAnotherTrail: true, usage: usage(.inUse)) == .inUseByOtherTrail)
        // A diagnostic shows before the use state (rule 6 before 7–9).
        let untrusted = try Self.physical(diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic())
        #expect(DeviceDisplayState.derive(untrusted, heldByAnotherTrail: false, usage: usage(.inUse)) == .needsAttention)

        // Rule 3: an absent device last on Wi-Fi with a request is reconnecting; last on the cable
        // alone it is disconnected even with a request (only plugging it in brings it back).
        func gone(lastTransport: DeviceTransport?, hadWireless: Bool? = nil) throws -> DeviceDescriptor {
            try #require(
                KnownDeviceMerge.merge(
                    present: Self.snapshot([]),
                    known: [
                        KnownDevice(
                            deviceID: connected.deviceID,
                            platform: .iOS,
                            name: "Gone",
                            runtime: "iOS 27",
                            firstSeenMilliseconds: 1,
                            lastSeenMilliseconds: 1,
                            lastTransport: lastTransport,
                            lastHadWirelessRoute: hadWireless
                        ),
                    ],
                    nowMilliseconds: 2
                ).snapshot.devices.first
            )
        }
        let goneWireless = try gone(lastTransport: .network)
        let goneCable = try gone(lastTransport: .usb)
        #expect(DeviceDisplayState.derive(goneWireless, heldByAnotherTrail: false, usage: usage(.reconnecting)) == .reconnecting)
        #expect(DeviceDisplayState.derive(goneCable, heldByAnotherTrail: false, usage: usage(.reconnecting)) == .disconnected)
        // On the cable with a Wi-Fi route listed too (Wi-Fi on plug): Wi-Fi may bring it back.
        let goneCableWithWireless = try gone(lastTransport: .usb, hadWireless: true)
        #expect(DeviceDisplayState.derive(goneCableWithWireless, heldByAnotherTrail: false, usage: usage(.reconnecting)) == .reconnecting)
        #expect(DeviceDisplayState.derive(try gone(lastTransport: nil), heldByAnotherTrail: false, usage: usage(.reconnecting)) == .disconnected)
        #expect(DeviceDisplayState.derive(goneWireless, heldByAnotherTrail: false, usage: usage(.free, requested: false)) == .disconnected)
        // A Wi-Fi device gone because the Local Network is denied does not come back by itself: disconnected
        // (typed code, never the message), even with a request and a Wi-Fi route listed.
        let deniedExplanation = PhysicalDeviceDiagnostic.localNetworkDenied.diagnostic(message: "Allow Trail in Settings.")
        let goneDenied = try #require(
            KnownDeviceMerge.merge(
                present: Self.snapshot([]),
                known: [
                    KnownDevice(
                        deviceID: connected.deviceID,
                        platform: .iOS,
                        name: "Gone",
                        runtime: "iOS 27",
                        firstSeenMilliseconds: 1,
                        lastSeenMilliseconds: 1,
                        lastTransport: .network,
                        lastHadWirelessRoute: true
                    ),
                ],
                nowMilliseconds: 2,
                disconnectionExplanations: [connected.deviceID: deniedExplanation]
            ).snapshot.devices.first
        )
        #expect(goneDenied.diagnostic?.code == "local_network_denied")
        #expect(DeviceDisplayState.derive(goneDenied, heldByAnotherTrail: false, usage: usage(.reconnecting)) == .disconnected)
        // Reconnecting beats a stale holder, like disconnected does (rule 3 before 5).
        #expect(DeviceDisplayState.derive(goneWireless, heldByAnotherTrail: true, usage: usage(.reconnecting)) == .reconnecting)

        // A virtual device: power rules first, then in use (a client holds a long lease).
        let sim = try Self.simulator()
        #expect(DeviceDisplayState.derive(sim, heldByAnotherTrail: false, usage: usage(.inUse, requested: false)) == .inUse)
        #expect(DeviceDisplayState.derive(sim, heldByAnotherTrail: false, usage: .free) == .on)
        let stoppedSim = try Self.simulator(started: false)
        #expect(DeviceDisplayState.derive(stoppedSim, heldByAnotherTrail: false, usage: usage(.inUse, requested: false)) == .off)
    }

    @Test("KnownDevice round-trips through JSON")
    func codableRoundTrip() throws {
        let record = KnownDevice(
            deviceID: try DeviceID(namespace: .androidDevice, nativeIdentifier: "R5CT"),
            platform: .android,
            name: "Pixel",
            runtime: "Android 16",
            hardwareModel: "Pixel 10",
            firstSeenMilliseconds: 1,
            lastSeenMilliseconds: 2,
            lastTransport: .network
        )
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(KnownDevice.self, from: data) == record)
    }

    @Test("A remembered Wi-Fi device deferred to another Trail stays connected and displays as inUseByOtherTrail")
    func deferredNetworkDeviceShowsInUseByOtherTrail() throws {
        let phoneID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-001A2B3C4D5E6F70")
        let remembered = KnownDevice(
            deviceID: phoneID,
            platform: .iOS,
            name: "iPhone de Ada",
            runtime: "iOS 27.2",
            hardwareModel: "iPhone18,2",
            modelName: "iPhone 17 Pro",
            firstSeenMilliseconds: 100,
            lastSeenMilliseconds: 200,
            lastTransport: .network,
            lastHadWirelessRoute: true
        )
        let merged = KnownDeviceMerge.merge(
            present: Self.snapshot([]),
            known: [remembered],
            nowMilliseconds: 500,
            deferredNetworkDevices: [phoneID]
        )
        let descriptor = try #require(merged.snapshot.devices.first)
        #expect(descriptor.name == "iPhone de Ada")
        #expect(descriptor.runtime == "iOS 27.2")
        #expect(descriptor.presence == .connected)
        #expect(descriptor.physicalConnection?.transports == [.network])
        #expect(descriptor.physicalConnection?.networkAddress == nil)
        #expect(merged.changed == false)
        #expect(DeviceDisplayState.derive(descriptor, heldByAnotherTrail: true) == .inUseByOtherTrail)
    }
}
