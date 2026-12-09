import Testing
@testable import TrailRuntime

struct DeviceDiscoveryTests {
    private struct Provider: DeviceDiscoveryProvider {
        let adapterID: String
        let devices: [DeviceDescriptor]
        let failure: TrailError?

        init(adapterID: String, devices: [DeviceDescriptor], failure: TrailError? = nil) {
            self.adapterID = adapterID
            self.devices = devices
            self.failure = failure
        }

        func discoverDevices() async throws -> [DeviceDescriptor] {
            if let failure {
                throw failure
            }
            return devices
        }
    }

    @Test("Discovery merges providers, collapses identical IDs and sorts deterministically")
    func deterministicMerge() async throws {
        let first = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "B",
            name: "iPhone B",
            timestamp: 10
        )
        let duplicate = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "B",
            name: "iPhone B",
            timestamp: 20
        )
        let earlier = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "A",
            name: "iPhone A",
            timestamp: 30
        )

        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "z", devices: [duplicate, earlier]),
            Provider(adapterID: "a", devices: [first]),
        ]).discover()

        #expect(snapshot.devices.map(\.deviceID.nativeIdentifier) == ["A", "B"])
        #expect(snapshot.devices[1].observedMonotonicNanoseconds == 20)
        #expect(snapshot.diagnostics.isEmpty)
    }

    @Test("Conflicting observations are excluded and diagnosed")
    func identityConflict() async throws {
        let original = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "A",
            name: "Original",
            timestamp: 10
        )
        let conflicting = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "A",
            name: "Conflicting",
            timestamp: 20
        )

        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "one", devices: [original]),
            Provider(adapterID: "two", devices: [conflicting]),
        ]).discover()

        #expect(snapshot.devices.isEmpty)
        #expect(snapshot.diagnostics.map(\.code) == ["device_identity_conflict"])
        #expect(snapshot.diagnostics[0].fields[0].value == original.deviceID.rawValue)
    }

    @Test("One provider failure does not hide healthy providers")
    func providerFailureIsObservable() async throws {
        let device = try descriptor(
            namespace: .iOSSimulator,
            nativeID: "A",
            name: "iPhone",
            timestamp: 10
        )
        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "healthy", devices: [device]),
            Provider(
                adapterID: "unavailable",
                devices: [],
                failure: TrailError(code: .runnerUnavailable, message: "Unavailable")
            ),
        ]).discover()

        #expect(snapshot.devices == [device])
        #expect(snapshot.diagnostics.map(\.code) == ["adapter_discovery_failed"])
        #expect(snapshot.diagnostics[0].fields.contains {
            $0.key == "cause" && $0.value == "runner_unavailable"
        })
    }

    private func descriptor(
        namespace: DeviceNamespace,
        nativeID: String,
        name: String,
        timestamp: UInt64,
        state: DeviceObservedState = .started
    ) throws -> DeviceDescriptor {
        let id = try DeviceID(namespace: namespace, nativeIdentifier: nativeID)
        let platform: DevicePlatform = namespace == .iOSSimulator ? .iOS : .android
        let environment: DeviceEnvironment = namespace == .iOSSimulator ? .simulator : .emulator
        return try DeviceDescriptor(
            deviceID: id,
            platform: platform,
            environment: environment,
            name: name,
            runtime: "Runtime",
            observedState: state,
            bootIdentity: state == .started ? "boot-\(nativeID)" : nil,
            observedMonotonicNanoseconds: timestamp
        )
    }
}
