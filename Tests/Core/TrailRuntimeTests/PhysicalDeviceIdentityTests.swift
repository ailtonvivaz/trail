import Foundation
import Testing
@testable import TrailRuntime

struct PhysicalDeviceIdentityTests {
    @Test(
        "Every namespace names exactly one platform and environment",
        arguments: [
            (DeviceNamespace.iOSSimulator, DevicePlatform.iOS, DeviceEnvironment.simulator),
            (.androidEmulator, .android, .emulator),
            (.iOSDevice, .iOS, .physical),
            (.androidDevice, .android, .physical),
        ]
    )
    func namespaceIdentity(
        namespace: DeviceNamespace,
        platform: DevicePlatform,
        environment: DeviceEnvironment
    ) {
        #expect(namespace.platform == platform)
        #expect(namespace.environment == environment)
    }

    @Test("Physical device IDs round-trip with their hardware identifier")
    func physicalIDsRoundTrip() throws {
        let iPhone = try DeviceID(
            namespace: .iOSDevice,
            nativeIdentifier: "00008150-001A2B3C4D5E6F70"
        )
        let phone = try DeviceID(namespace: .androidDevice, nativeIdentifier: "R5CT21ABCDE")

        #expect(iPhone.rawValue == "ios-device:00008150-001A2B3C4D5E6F70")
        #expect(phone.rawValue == "android-device:R5CT21ABCDE")
        #expect(try DeviceID(validating: iPhone.rawValue) == iPhone)
        #expect(try DeviceID(validating: phone.rawValue) == phone)
    }

    @Test("A physical descriptor carries its connection")
    func physicalDescriptor() throws {
        let device = try physical(transports: [.network, .usb], active: .usb)

        #expect(device.environment == .physical)
        #expect(device.physicalConnection?.transports == [.usb, .network])
        #expect(device.physicalConnection?.activeTransport == .usb)
        #expect(device.physicalConnection?.hardwareModel == "iPhone18,1")
    }

    @Test("A physical descriptor without a connection is rejected")
    func physicalNeedsConnection() throws {
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "udid"),
                platform: .iOS,
                environment: .physical,
                name: "iPhone",
                runtime: "iOS 27.2",
                observedState: .started,
                observedMonotonicNanoseconds: 1
            )
        }
    }

    @Test("A virtual descriptor with a physical connection is rejected")
    func virtualRejectsConnection() throws {
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim"),
                platform: .iOS,
                environment: .simulator,
                name: "iPhone 17 Pro",
                runtime: "iOS 27.2",
                observedState: .started,
                physicalConnection: PhysicalDeviceConnection(
                    transports: [.usb],
                    activeTransport: .usb,
                    hardwareModel: "iPhone18,1"
                ),
                observedMonotonicNanoseconds: 1
            )
        }
    }

    @Test("A physical namespace cannot claim a virtual environment")
    func physicalNamespaceBijection() throws {
        #expect(throws: TrailError.self) {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: "serial"),
                platform: .android,
                environment: .emulator,
                name: "Pixel",
                runtime: "Android 17",
                observedState: .started,
                observedMonotonicNanoseconds: 1
            )
        }
    }

    @Test("The active transport must be one of the device's transports")
    func activeTransportIsListed() {
        #expect(throws: TrailError.self) {
            try PhysicalDeviceConnection(
                transports: [.network],
                activeTransport: .usb,
                hardwareModel: "Pixel 10"
            )
        }
    }

    @Test("A connection needs a transport and a hardware model")
    func connectionInvariants() {
        #expect(throws: TrailError.self) {
            try PhysicalDeviceConnection(transports: [], activeTransport: .usb, hardwareModel: "x")
        }
        #expect(throws: TrailError.self) {
            try PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "")
        }
    }

    @Test("Duplicate transports collapse and keep a stable order")
    func transportsAreCanonical() throws {
        let connection = try PhysicalDeviceConnection(
            transports: [.network, .usb, .network],
            activeTransport: .network,
            hardwareModel: "Pixel 10"
        )
        #expect(connection.transports == [.usb, .network])
    }

    @Test("Trail cannot start a physical device, so it is never observed stopped")
    func physicalIsNeverStopped() {
        #expect(throws: TrailError.self) {
            try physical(state: .stopped)
        }
    }

    @Test("A physical device that is not ready must say why")
    func notReadyNeedsDiagnostic() throws {
        #expect(throws: TrailError.self) {
            try physical(state: .unavailable, diagnostic: nil)
        }

        let untrusted = try physical(
            state: .unavailable,
            diagnostic: PhysicalDeviceDiagnostic.deviceUntrusted.diagnostic()
        )
        #expect(untrusted.diagnostic?.code == "device_untrusted")
    }

    @Test(
        "Physical diagnostic codes are stable wire values",
        arguments: [
            (PhysicalDeviceDiagnostic.deviceUntrusted, "device_untrusted"),
            (.deviceDisconnected, "device_disconnected"),
            (.developerModeDisabled, "developer_mode_disabled"),
            (.developerDiskImageMissing, "ddi_missing"),
            (.osVersionUnsupported, "os_version_unsupported"),
            (.blockedByVendor, "blocked_by_oem"),
            (.requiresUnlock, "requires_unlock"),
            (.physicalUnsupported, "physical_unsupported"),
            (.mediaSessionBusy, "media_session_busy"), (.mediaSessionTaken, "media_session_taken"),
            (.accessibilityServiceUnresponsive, "accessibility_service_unresponsive"),
            (.screenOff, "screen_off"),
        ]
    )
    func diagnosticCodes(diagnostic: PhysicalDeviceDiagnostic, code: String) {
        #expect(diagnostic.rawValue == code)
        #expect(diagnostic.diagnostic().code == code)
        #expect(!diagnostic.diagnostic().message.isEmpty)
    }

    @Test("A transport change is a new observation, not an identity conflict")
    func transportChangeIsObservation() async throws {
        let usb = try physical(transports: [.usb], active: .usb, timestamp: 10)
        let network = try physical(transports: [.network], active: .network, timestamp: 20)

        #expect(!usb.hasSameObservation(as: network))

        struct Provider: DeviceDiscoveryProvider {
            let adapterID: String
            let devices: [DeviceDescriptor]
            func discoverDevices() async throws -> [DeviceDescriptor] { devices }
        }
        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "ios-device", devices: [network]),
        ]).discover()
        #expect(snapshot.devices == [network])
        #expect(snapshot.diagnostics.isEmpty)
    }

    @Test("Physical devices sort after virtual devices of the same platform")
    func deterministicOrder() throws {
        let simulator = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim"),
            platform: .iOS,
            environment: .simulator,
            name: "Z simulator",
            runtime: "iOS 27.2",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
        let device = try physical()

        #expect(DeviceDescriptor.deterministicLessThan(simulator, device))
    }

    @Test("The physical connection survives JSON coding")
    func codable() throws {
        let device = try physical(transports: [.usb, .network], active: .network)
        let decoded = try JSONDecoder().decode(
            DeviceDescriptor.self,
            from: JSONEncoder().encode(device)
        )
        #expect(decoded == device)
    }

    private func physical(
        transports: [DeviceTransport] = [.usb],
        active: DeviceTransport = .usb,
        state: DeviceObservedState = .started,
        diagnostic: SafeDiagnostic? = nil,
        timestamp: UInt64 = 1
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001"),
            platform: .iOS,
            environment: .physical,
            name: "iPhone de Ada",
            runtime: "iOS 27.2",
            observedState: state,
            diagnostic: diagnostic,
            physicalConnection: PhysicalDeviceConnection(
                transports: transports,
                activeTransport: active,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: timestamp
        )
    }
}
