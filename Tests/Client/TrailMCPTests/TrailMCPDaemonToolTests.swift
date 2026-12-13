import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP daemon tool")
struct TrailMCPDaemonToolTests {
    @Test("reports readiness and adapter health in the closed output schema")
    func outputConforms() async throws {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "daemon")
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.daemonHealth = {
            DaemonHealth(
                daemonBootID: "boot-1",
                adapters: [
                    AdapterHealth(adapterID: "ios-simulator", status: .ready),
                    AdapterHealth(
                        adapterID: "android-emulator",
                        status: .notConfigured,
                        diagnostic: SafeDiagnostic(code: "android_sdk_not_found", message: "No SDK.")
                    ),
                ],
                metadata: metadata
            )
        }
        handlers.hostReadiness = {
            HostReadinessReport(
                canUseTrail: true,
                probes: [
                    HostReadinessProbe(
                        adapterID: "ios-simulator",
                        platform: .ios,
                        status: .ready,
                        availableDeviceCount: 3,
                        diagnostic: nil
                    ),
                    HostReadinessProbe(
                        adapterID: "android-emulator",
                        platform: .android,
                        status: .notConfigured,
                        availableDeviceCount: 0,
                        diagnostic: nil,
                        setupReason: .androidSDKNotFound
                    ),
                ],
                metadata: metadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(DaemonTool.definitions(client: client).first)

        let result = try await tool.handler([:])
        let output = try #require(result.structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
        #expect(tool.tool.annotations.readOnlyHint == true)
        #expect(await client.invocations == [.hostReadiness, .daemonHealth])
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["operation": "stop"])
        }
    }
}

@Suite("TrailMCP doctor tool")
struct TrailMCPDoctorToolTests {
    @Test("returns the canonical readiness report at the root, read-only, same verdict as the CLI")
    func outputIsTheReport() async throws {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "doctor")
        let report = HostReadinessReport(
            canUseTrail: false,
            configurationRequired: false,
            probes: [
                HostReadinessProbe(
                    adapterID: "ios-simulator",
                    platform: .ios,
                    status: .blocked,
                    availableDeviceCount: 0,
                    diagnostic: SafeDiagnostic(
                        code: "host_platform_has_no_devices",
                        message: "No usable virtual devices."
                    )
                ),
                HostReadinessProbe(
                    adapterID: "android-emulator",
                    platform: .android,
                    status: .notConfigured,
                    availableDeviceCount: 0,
                    diagnostic: SafeDiagnostic(code: "android_sdk_not_found", message: "No SDK."),
                    setupReason: .androidSDKNotFound
                ),
            ],
            metadata: metadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.hostReadiness = { report }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(DoctorTool.definitions(client: client).first)
        #expect(tool.tool.name == "run_doctor")
        #expect(tool.tool.annotations.readOnlyHint == true)

        let result = try await tool.handler([:])
        let output = try #require(result.structuredContent)
        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
        #expect(output.objectValue?["canUseTrail"]?.boolValue == false)
        // Setup could not be read: the cause is in the data as well as in the text.
        let unavailable = output.objectValue?["setupUnavailable"]?.objectValue
        #expect(unavailable?["code"]?.stringValue == "capability_unavailable")
        #expect(unavailable?["message"]?.stringValue == "Platform setup is unavailable here.")
        #expect(output.objectValue?["setup"] == nil)
        #expect(
            DoctorTool.setupSummary(nil, failure: TrailPlatformSetupUnavailable(
                code: "capability_unavailable", message: "Platform setup is unavailable here."
            )) == " Setup state unavailable: Platform setup is unavailable here."
        )
        #expect(output.objectValue?["probes"]?.arrayValue?.count == 2)
        #expect(
            DoctorTool.summary(report)
                == "Trail cannot run on this Mac; platforms: ios blocked [host_platform_has_no_devices], android notConfigured [android_sdk_not_found]."
        )
        #expect(await client.invocations == [.hostReadiness])
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["fix": true])
        }
    }

    @Test("a physical adapter's host checks conform to the closed schema and show in the summary")
    func physicalHostChecksConform() async throws {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "doctor")
        let report = HostReadinessReport(
            canUseTrail: false,
            configurationRequired: false,
            probes: [
                HostReadinessProbe(
                    adapterID: "android-device",
                    platform: .android,
                    status: .unavailable,
                    availableDeviceCount: 0,
                    diagnostic: SafeDiagnostic(
                        code: "adb_server_unavailable",
                        message: "The adb server is not running on port 5037."
                    ),
                    toolchain: HostToolchainEvidence(
                        selection: "android_sdk",
                        path: "/sdk/platform-tools/adb",
                        version: "37.0.1",
                        build: "14910828"
                    ),
                    environment: .physical,
                    hostChecks: [
                        ReadinessCheck(
                            code: "adb_server",
                            status: .blocked,
                            diagnostic: SafeDiagnostic(
                                code: "adb_server_unavailable",
                                message: "The adb server is not running on port 5037."
                            )
                        ),
                    ]
                ),
            ],
            metadata: metadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.hostReadiness = { report }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(DoctorTool.definitions(client: client).first)

        let result = try await tool.handler([:])
        let output = try #require(result.structuredContent)
        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
        #expect(
            DoctorTool.summary(report)
                == "Trail cannot run on this Mac; platforms: android device unavailable [adb_server_unavailable], 1 check(s) need attention."
        )
    }
}
