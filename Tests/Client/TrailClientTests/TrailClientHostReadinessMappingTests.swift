import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient host-readiness mapping")
struct TrailClientHostReadinessMappingTests {
    @Test("Maps typed provider diagnostics and report availability")
    func mapsReport() throws {
        let report = try GeneratedModelMapper.hostReadiness(.init(
            canUseTrail: true,
            probes: [
                .init(
                    adapterId: "ios-simulator",
                    platform: .ios,
                    status: .ready,
                    availableDeviceCount: 2
                ),
                .init(
                    adapterId: "android-emulator",
                    platform: .android,
                    status: .unavailable,
                    availableDeviceCount: 0,
                    diagnostic: .init(
                        code: "android_host_tool_not_found",
                        message: "Android host tooling was not found.",
                        fields: [.init(key: "tool", value: "adb")]
                    )
                ),
            ],
            metadata: .init(
                protocolVersion: .init(
                    major: Int(TrailProtocolVersion.current.major),
                    minor: Int(TrailProtocolVersion.current.minor)
                ),
                correlationId: "corr-host-readiness"
            )
        ))

        #expect(report.canUseTrail)
        #expect(report.probes.map(\.platform) == [.ios, .android])
        #expect(report.probes.map(\.status) == [.ready, .unavailable])
        #expect(report.probes[1].diagnostic?.code == "android_host_tool_not_found")
        #expect(report.metadata.protocolVersion == .current)
    }

    @Test("Rejects an inconsistent aggregate availability flag")
    func rejectsInconsistentAggregate() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.hostReadiness(.init(
                canUseTrail: false,
                probes: [
                    .init(
                        adapterId: "ios-simulator",
                        platform: .ios,
                        status: .ready,
                        availableDeviceCount: 1
                    ),
                ],
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-host-readiness-invalid"
                )
            ))
        }
    }

    @Test("The physical fields map to the client model; a probe without them reads as virtual")
    func mapsPhysicalDoctorFields() throws {
        let metadata = Components.Schemas.ResponseMetadata(
            protocolVersion: .init(
                major: Int(TrailProtocolVersion.current.major),
                minor: Int(TrailProtocolVersion.current.minor)
            ),
            correlationId: "corr-host-readiness-physical"
        )
        let report = try GeneratedModelMapper.hostReadiness(.init(
            canUseTrail: false,
            probes: [
                .init(
                    adapterId: "android-device",
                    platform: .android,
                    status: .unavailable,
                    availableDeviceCount: 0,
                    diagnostic: .init(
                        code: "adb_server_unavailable",
                        message: "The adb server is not running on port 5037."
                    ),
                    toolchain: .init(selection: "android_sdk", path: "/sdk/adb", version: "37.0.1"),
                    environment: .physical,
                    hostChecks: [
                        .init(
                            code: "adb_server",
                            status: .blocked,
                            diagnostic: .init(
                                code: "adb_server_unavailable",
                                message: "The adb server is not running on port 5037."
                            )
                        ),
                    ]
                ),
                .init(
                    adapterId: "android-emulator",
                    platform: .android,
                    status: .blocked,
                    availableDeviceCount: 0,
                    diagnostic: .init(code: "host_platform_has_no_devices", message: "None.")
                ),
            ],
            metadata: metadata
        ))

        let physical = try #require(report.probes.first { $0.adapterID == "android-device" })
        let virtual = try #require(report.probes.first { $0.adapterID == "android-emulator" })
        #expect(physical.environment == .physical)
        #expect(physical.hostChecks.map(\.code) == ["adb_server"])
        #expect(physical.hostChecks.first?.status == .blocked)
        #expect(physical.toolchain?.selection == "android_sdk")
        #expect(virtual.environment == .emulator)
        #expect(virtual.hostChecks.isEmpty)
        #expect(virtual.physicalDevices.isEmpty)
    }

    @Test("A check that did not pass without a diagnostic is rejected")
    func rejectsFailedCheckWithoutDiagnostic() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.hostReadiness(.init(
                canUseTrail: false,
                probes: [
                    .init(
                        adapterId: "android-device",
                        platform: .android,
                        status: .unavailable,
                        availableDeviceCount: 0,
                        diagnostic: .init(code: "adb_server_unavailable", message: "Down."),
                        hostChecks: [.init(code: "adb_server", status: .blocked)]
                    ),
                ],
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-host-readiness-bad-check"
                )
            ))
        }
    }
}
