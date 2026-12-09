import Testing
@testable import TrailRuntime

@Suite("Optional host platforms")
struct HostPlatformConfigurationTests {
    private struct Provider: DeviceDiscoveryProvider {
        let adapterID: String
        let configuration: HostPlatformConfiguration
        let failure: TrailError?

        func hostPlatformConfiguration() async -> HostPlatformConfiguration { configuration }

        func discoverDevices() async throws -> [DeviceDescriptor] {
            if let failure { throw failure }
            if case .notConfigured = configuration {
                Issue.record("A not-configured provider must not be asked to discover")
            }
            return []
        }
    }

    private static let androidAbsent = HostPlatformSetup(
        adapterID: "android-emulator",
        platform: .android,
        reason: .androidSDKNotFound
    )
    private static let iOSAbsent = HostPlatformSetup(
        adapterID: "ios-simulator",
        platform: .iOS,
        reason: .xcodeNotInstalled
    )

    private static func readyIOS() throws -> HostReadinessProbe {
        try HostReadinessProbe(
            adapterID: "ios-simulator",
            platform: .iOS,
            status: .ready,
            availableDeviceCount: 2
        )
    }

    @Test("Case 1: an absent toolchain is informational, never a discovery diagnostic")
    func absentToolchainIsNotADiagnostic() async {
        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "android-emulator", configuration: .notConfigured(Self.androidAbsent), failure: nil),
            Provider(adapterID: "ios-simulator", configuration: .configured, failure: nil),
        ]).discover()

        #expect(snapshot.diagnostics.isEmpty)
        #expect(snapshot.notConfigured == [Self.androidAbsent])
        #expect(!snapshot.configurationRequired)
    }

    @Test("Case 2: one configured platform keeps Trail usable")
    func oneConfiguredPlatformIsUsable() throws {
        let report = HostReadinessReport(probes: [
            try HostReadinessProbe.notConfigured(Self.androidAbsent),
            try Self.readyIOS(),
        ])

        #expect(report.canUseTrail)
        #expect(!report.configurationRequired)
        #expect(report.probes.map(\.status) == [.ready, .notConfigured])
        #expect(report.probes[1].diagnostic?.code == "host_platform_not_configured")
    }

    @Test("Case 3: zero configured platforms require configuration, not degradation")
    func zeroConfiguredPlatformsRequireConfiguration() async throws {
        let report = HostReadinessReport(probes: [
            try HostReadinessProbe.notConfigured(Self.androidAbsent),
            try HostReadinessProbe.notConfigured(Self.iOSAbsent),
        ])
        #expect(!report.canUseTrail)
        #expect(report.configurationRequired)

        let snapshot = await DeviceDiscovery(providers: [
            Provider(adapterID: "android-emulator", configuration: .notConfigured(Self.androidAbsent), failure: nil),
            Provider(adapterID: "ios-simulator", configuration: .notConfigured(Self.iOSAbsent), failure: nil),
        ]).discover()
        #expect(snapshot.configurationRequired)
        #expect(snapshot.diagnostics.isEmpty)
    }

    @Test("Case 4: a configured platform that fails stays a failure")
    func configuredFailureStaysAFailure() async throws {
        let snapshot = await DeviceDiscovery(providers: [
            Provider(
                adapterID: "android-emulator",
                configuration: .configured,
                failure: TrailError(code: .hostTransportUnavailable, message: "adb server failed.")
            ),
        ]).discover()
        #expect(snapshot.notConfigured.isEmpty)
        #expect(snapshot.diagnostics.map(\.code) == ["adapter_discovery_failed"])
        #expect(!snapshot.configurationRequired)

        let report = HostReadinessReport(probes: [
            try HostReadinessProbe.unavailable(
                adapterID: "android-emulator",
                namespace: .androidEmulator,
                diagnostic: SafeDiagnostic(code: "host_readiness_probe_failed", message: "Failed.")
            ),
            try HostReadinessProbe.notConfigured(Self.iOSAbsent),
        ])
        #expect(!report.canUseTrail)
        #expect(!report.configurationRequired)
    }
}
