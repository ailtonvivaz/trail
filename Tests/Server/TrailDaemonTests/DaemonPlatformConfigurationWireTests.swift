import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon platform configuration wire")
struct DaemonPlatformConfigurationWireTests {
    private static let androidAbsent = HostPlatformSetup(
        adapterID: "android-emulator",
        platform: .android,
        reason: .androidSDKNotFound
    )

    @Test("notConfigured crosses the wire for the probe and the device list")
    func notConfiguredProjection() throws {
        let report = HostReadinessReport(probes: [
            try HostReadinessProbe.notConfigured(Self.androidAbsent),
            try HostReadinessProbe(
                adapterID: "ios-simulator",
                platform: .iOS,
                status: .ready,
                availableDeviceCount: 1
            ),
        ])
        let current = DaemonWireMapper.hostReadiness(
            report,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(current.probes.map(\.status) == [.ready, .notConfigured])
        #expect(current.configurationRequired == false)
        #expect(current.canUseTrail)

        let snapshot = DeviceDiscoverySnapshot(
            devices: [],
            diagnostics: [],
            notConfigured: [Self.androidAbsent]
        )
        let list = try DaemonWireMapper.deviceList(
            snapshot,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(list.diagnostics.isEmpty)
        #expect(list.notConfigured?.map(\.reason) == [.androidSdkNotFound])
    }

    @Test("The physical Doctor fields cross the wire")
    func physicalDoctorFields() throws {
        let blocked = try ReadinessCheck(
            code: "adb_server",
            status: .blocked,
            diagnostic: SafeDiagnostic(
                code: "adb_server_unavailable",
                message: "The adb server is not running on port 5037."
            )
        )
        let report = HostReadinessReport(probes: [
            try HostReadinessProbe.unavailable(
                adapterID: "android-device",
                namespace: .androidDevice,
                diagnostic: try #require(blocked.diagnostic),
                hostChecks: [blocked]
            ),
        ])
        let current = DaemonWireMapper.hostReadiness(
            report,
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        let probe = try #require(current.probes.first)
        #expect(probe.environment == .physical)
        #expect(probe.hostChecks?.map(\.code) == ["adb_server"])
        #expect(probe.hostChecks?.first?.status == .blocked)
        #expect(probe.physicalDevices == nil)
    }
}
