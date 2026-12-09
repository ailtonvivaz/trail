import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon physical device wire")
struct DaemonPhysicalDeviceWireTests {
    @Test("The device list carries physical devices with their connection")
    func listsPhysicalDevices() throws {
        let simulator = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim"),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone 17 Pro",
            runtime: "iOS 27.2",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
        let phone = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: "R5CT21ABCDE"),
            platform: .android,
            environment: .physical,
            name: "Galaxy S26",
            runtime: "Android 17",
            observedState: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic(),
            physicalConnection: PhysicalDeviceConnection(
                transports: [.network, .usb],
                activeTransport: .usb,
                hardwareModel: "SM-S941B"
            ),
            observedMonotonicNanoseconds: 1
        )
        let snapshot = DeviceDiscoverySnapshot(devices: [simulator, phone], diagnostics: [])

        let current = try DaemonWireMapper.deviceList(
            snapshot,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(current.devices.map(\.deviceId) == [simulator.deviceID.rawValue, phone.deviceID.rawValue])
        let wirePhone = try #require(current.devices.last)
        #expect(wirePhone.environment == .physical)
        #expect(wirePhone.diagnostic?.code == "device_untrusted")
        #expect(wirePhone.physicalConnection?.transports == [.usb, .network])
        #expect(wirePhone.physicalConnection?.activeTransport == .usb)
        #expect(wirePhone.physicalConnection?.hardwareModel == "SM-S941B")
        #expect(current.devices.first?.physicalConnection == nil)
    }

    @Test("The device carries its manufacturer; absent when the platform does not say")
    func carriesManufacturer() throws {
        func phone(_ id: String, manufacturer: String?) throws -> DeviceDescriptor {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: id),
                platform: .android,
                environment: .physical,
                name: "Redmi Note 13",
                runtime: "Android 14",
                manufacturer: manufacturer,
                observedState: .started,
                physicalConnection: PhysicalDeviceConnection(
                    transports: [.usb], activeTransport: .usb, hardwareModel: "23129RAA4G", wirelessSetUp: false),
                observedMonotonicNanoseconds: 1
            )
        }
        let snapshot = DeviceDiscoverySnapshot(
            devices: [try phone("a", manufacturer: "Xiaomi"), try phone("b", manufacturer: nil)], diagnostics: [])
        let current = try DaemonWireMapper.deviceList(
            snapshot, correlationID: "c", protocolVersion: ProtocolVersion(major: 0, minor: 1))
        #expect(current.devices.map(\.manufacturer) == ["Xiaomi", nil])
    }

    @Test("The device carries its model name")
    func carriesModelName() throws {
        let simulator = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim"),
            platform: .iOS,
            environment: .simulator,
            name: "My test phone",
            runtime: "iOS 27.2",
            hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
            modelName: "iPhone 17 Pro",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
        let snapshot = DeviceDiscoverySnapshot(devices: [simulator], diagnostics: [])

        let current = try DaemonWireMapper.deviceList(
            snapshot,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(current.devices.first?.modelName == "iPhone 17 Pro")
        #expect(current.devices.first?.hardwareModel == simulator.hardwareModel)
    }
}
