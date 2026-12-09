import Foundation
import Testing

@testable import TrailRuntime

@Suite("Host readiness of physical adapters")
struct HostReadinessPhysicalTests {
    private static func device(
        _ native: String,
        state: DeviceObservedState
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: native),
            platform: .android,
            environment: .physical,
            name: "Phone",
            runtime: "Android 15",
            observedState: state,
            diagnostic: state == .unavailable
                ? SafeDiagnostic(code: "device_untrusted", message: "Not authorized.")
                : nil,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "moto g54"
            ),
            observedMonotonicNanoseconds: 1
        )
    }

    @Test("A physical adapter with nothing connected is blocked with stable guidance hints")
    func noneConnected() throws {
        let probe = try HostReadinessProbe.discovery(
            adapterID: "android-device",
            namespace: .androidDevice,
            devices: []
        )
        #expect(probe.status == .blocked)
        #expect(probe.environment == .physical)
        #expect(probe.diagnostic?.code == "physical_device_none_connected")
        #expect(
            probe.diagnostic?.fields.filter { $0.key == "hint" }.map(\.value)
                == ["usb_debugging", "unlock_after_restart"]
        )
    }

    @Test("Devices listed but none usable is physical_device_not_ready")
    func listedButNotUsable() throws {
        let probe = try HostReadinessProbe.discovery(
            adapterID: "android-device",
            namespace: .androidDevice,
            devices: [try Self.device("TESTSERIAL01", state: .unavailable)]
        )
        #expect(probe.status == .blocked)
        #expect(probe.diagnostic?.code == "physical_device_not_ready")
    }

    @Test("A virtual adapter keeps the virtual-device wording and environment")
    func virtualKeepsItsWording() throws {
        let probe = try HostReadinessProbe.discovery(
            adapterID: "android-emulator",
            namespace: .androidEmulator,
            devices: []
        )
        #expect(probe.environment == .emulator)
        #expect(probe.diagnostic?.code == "host_platform_has_no_devices")
        #expect(probe.hostChecks.isEmpty)
    }

    @Test("Per-device readiness is rejected on a virtual probe")
    func physicalDevicesOnlyForPhysical() throws {
        let readiness = PhysicalDeviceReadiness(
            deviceID: try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01"),
            name: "Phone",
            checks: []
        )
        #expect(throws: TrailError.self) {
            _ = try HostReadinessProbe(
                adapterID: "android-emulator",
                platform: .android,
                status: .ready,
                availableDeviceCount: 1,
                physicalDevices: [readiness]
            )
        }
    }

    @Test("A check that did not pass requires a diagnostic")
    func failedCheckNeedsDiagnostic() throws {
        #expect(throws: TrailError.self) {
            _ = try ReadinessCheck(code: "adb_server", status: .blocked)
        }
        #expect(try ReadinessCheck.passed("adb_server").status == .passed)
    }

    @Test("Codable reads a probe without environment as virtual, without checks")
    func decodesPre186Probe() throws {
        let json = """
        {"adapterID":"android-emulator","platform":"android","status":"ready","availableDeviceCount":1}
        """
        let probe = try JSONDecoder().decode(HostReadinessProbe.self, from: Data(json.utf8))
        #expect(probe.environment == .emulator)
        #expect(probe.hostChecks.isEmpty)
        #expect(probe.physicalDevices.isEmpty)
    }

    @Test("Codable round-trips the host checks and the environment")
    func roundTripsChecks() throws {
        let check = try ReadinessCheck(
            code: "adb_client_match",
            status: .attention,
            diagnostic: SafeDiagnostic(
                code: "adb_server_version_mismatch",
                message: "Two adb installs.",
                fields: [.init(key: "serverVersion", value: "41")]
            )
        )
        let probe = try HostReadinessProbe.discovery(
            adapterID: "android-device",
            namespace: .androidDevice,
            devices: [try Self.device("TESTSERIAL01", state: .started)],
            hostChecks: [check]
        )
        let decoded = try JSONDecoder().decode(
            HostReadinessProbe.self,
            from: JSONEncoder().encode(probe)
        )
        #expect(decoded == probe)
        #expect(decoded.environment == .physical)
        #expect(decoded.hostChecks == [check])
    }
}
