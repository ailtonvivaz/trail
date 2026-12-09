import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Deleting a virtual device in the daemon", .timeLimit(.minutes(1)))
struct DeleteDeviceTests {
    private static let nativeIdentifier = "4C6A71AA-C208-467E-88F1-306E0BF46F65"

    private static func simulator(state: DeviceObservedState) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeIdentifier),
            platform: .iOS,
            environment: .simulator,
            name: "Test Sim",
            runtime: "iOS 27.0",
            observedState: state,
            bootIdentity: state == .started ? "boot-sim" : nil,
            observedMonotonicNanoseconds: 1
        )
    }

    private static func phone() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "iphone-1"),
            platform: .iOS,
            environment: .physical,
            name: "Test iPhone",
            runtime: "iOS 27.1",
            observedState: .started,
            bootIdentity: "boot-iphone",
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: 1
        )
    }

    private struct Rig {
        let service: DaemonRuntimeService
        let virtual: FakeSessionAdapter
    }

    private static func rig(
        virtual: [DeviceDescriptor],
        physical: [DeviceDescriptor] = [],
        ownership: any DeviceOwnershipRegistry = UnsharedDeviceOwnershipRegistry()
    ) throws -> Rig {
        let physicalAdapter = FakeSessionAdapter(
            adapterID: "fake-ios-device",
            namespace: .iOSDevice,
            devices: physical
        )
        let virtualAdapter = FakeSessionAdapter(devices: virtual)
        let service = try DaemonRuntimeService(
            daemonBootID: "daemon-delete-\(UUID().uuidString)",
            adapters: [physicalAdapter, virtualAdapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
            ownership: ownership,
            knownDevices: InMemoryKnownDeviceStore()
        )
        return Rig(service: service, virtual: virtualAdapter)
    }

    @Test("A device that is off is deleted and leaves the list")
    func deletesStoppedDevice() async throws {
        let sim = try Self.simulator(state: .stopped)
        let rig = try Self.rig(virtual: [sim])
        _ = await rig.service.discoverDevices()

        try await rig.service.deleteDevice(deviceID: sim.deviceID)

        #expect(await rig.virtual.deletedDevices() == [sim.deviceID])
        let after = await rig.service.discoverDevices()
        #expect(!after.devices.contains { $0.deviceID == sim.deviceID })
    }

    @Test("A device that is on is stopped first, then deleted")
    func stopsThenDeletes() async throws {
        let sim = try Self.simulator(state: .started)
        let rig = try Self.rig(virtual: [sim])
        _ = await rig.service.discoverDevices()

        try await rig.service.deleteDevice(deviceID: sim.deviceID)

        let events = await rig.virtual.recordedEvents()
        #expect(events.contains { $0.stage == .stop && $0.deviceID == sim.deviceID })
        #expect(await rig.virtual.deletedDevices() == [sim.deviceID])
        let after = await rig.service.discoverDevices()
        #expect(!after.devices.contains { $0.deviceID == sim.deviceID })
    }

    @Test("A physical device is refused with invalid_argument and stays")
    func refusesPhysical() async throws {
        let phone = try Self.phone()
        let rig = try Self.rig(virtual: [], physical: [phone])
        _ = await rig.service.discoverDevices()
        do {
            try await rig.service.deleteDevice(deviceID: phone.deviceID)
            Issue.record("Expected invalid_argument")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(error.details.contains { $0.key == "environment" && $0.value == "physical" })
        }
        let after = await rig.service.discoverDevices()
        #expect(after.devices.contains { $0.deviceID == phone.deviceID })
    }

    @Test("An unlisted device is not found")
    func refusesUnlisted() async throws {
        let rig = try Self.rig(virtual: [])
        do {
            try await rig.service.deleteDevice(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "never-seen")
            )
            Issue.record("Expected device_not_found")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
        }
    }

    @Test("A device another Trail holds is refused with device_in_use and nothing is deleted")
    func refusesHeldByOtherTrail() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-delete-owners-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func registry(pid: Int32, home: String) -> FileDeviceOwnershipRegistry {
            FileDeviceOwnershipRegistry(
                directory: folder,
                dataHome: URL(fileURLWithPath: home),
                executable: URL(fileURLWithPath: "/w/\(home)/traild"),
                buildIdentity: "uuid:this-build",
                processID: pid,
                processIsAlive: { _ in true }
            )
        }
        let sim = try Self.simulator(state: .started)
        let other = registry(pid: 101, home: "/homes/other")
        let held = try other.acquire(sim.deviceID)
        defer { held.release() }
        let rig = try Self.rig(virtual: [sim], ownership: registry(pid: 202, home: "/homes/this"))
        _ = await rig.service.discoverDevices()

        do {
            try await rig.service.deleteDevice(deviceID: sim.deviceID)
            Issue.record("Expected device_in_use")
        } catch let error as TrailError {
            #expect(error.code == .deviceInUse)
            #expect(error.details.contains(.init(key: "holderDataHome", value: "/homes/other")))
        }
        #expect(await rig.virtual.deletedDevices().isEmpty)
    }
}
