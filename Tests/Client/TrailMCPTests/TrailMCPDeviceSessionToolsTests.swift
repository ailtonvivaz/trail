import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP device and session tools")
struct TrailMCPDeviceSessionToolsTests {
    @Test("catalog order, schemas, and annotations are deterministic")
    func catalogContract() throws {
        let definitions = DeviceSessionTools.definitions(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil
        )

        #expect(
            definitions.map(\.tool.name) == [
                "list_devices",
                "start_device",
                "stop_device",
                "get_device_model",
                "list_sessions",
                "probe_session",
            ]
        )

        let devices = definitions[0].tool
        #expect(devices.annotations.readOnlyHint == true)
        let devicesInput = try #require(devices.inputSchema.objectValue)
        #expect(devicesInput["additionalProperties"] == false)
        #expect(devicesInput["required"]?.arrayValue?.contains("operation") != true)

        let power = definitions.named("stop_device")!.tool
        let start = definitions.named("start_device")!.tool
        #expect(start.annotations.destructiveHint == false)
        #expect(start.annotations.idempotentHint == true)
        #expect(power.annotations.readOnlyHint == false)
        // stop and restart end the device's Session for every client.
        #expect(power.annotations.destructiveHint == true)
        #expect(power.annotations.idempotentHint == false)
        let powerInput = try #require(power.inputSchema.objectValue)
        let powerBranches = try #require(powerInput["oneOf"]?.arrayValue)
        #expect(powerBranches.count == 2)
        #expect(powerBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        // Each tool lists only its own results: the device list, or the lifecycle receipts.
        let devicesOutput = try #require(devices.outputSchema?.objectValue)
        // One closed shape each (no detail).
        #expect(devicesOutput["anyOf"] == nil)
        #expect(devicesOutput["additionalProperties"] == false)
        #expect(devicesOutput["properties"]?.objectValue?["devices"] != nil)
        let powerOutput = try #require(power.outputSchema?.objectValue)
        #expect(powerOutput["anyOf"] == nil)
        #expect(powerOutput["additionalProperties"] == false)

        for definition in definitions.dropFirst(3) {
            #expect(definition.tool.annotations.readOnlyHint == true)
            #expect(definition.tool.annotations.destructiveHint == false)
            #expect(definition.tool.annotations.idempotentHint == true)
            #expect(definition.tool.annotations.openWorldHint == false)

            let input = try #require(definition.tool.inputSchema.objectValue)
            #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
            #expect(input["additionalProperties"] == false)

            let outputSchema = try #require(definition.tool.outputSchema?.objectValue)
            #expect(outputSchema["$schema"] == .string(TrailMCPSchema.dialect))
            #expect(outputSchema["additionalProperties"] == false)
        }

        let probeInput = try #require(definitions.named("probe_session")?.tool.inputSchema.objectValue)
        let probeProperties = try #require(probeInput["properties"]?.objectValue)
        #expect(probeProperties.keys.sorted() == ["deviceId"])
        #expect(probeInput["required"] == nil)
    }

    @Test("devices and sessions dispatch exactly once and preserve structured outputs")
    func listDispatch() async throws {
        let deviceList = makeDeviceList([
            makeDevice(id: "ios:one", state: .started),
            makeDevice(id: "ios:two", state: .stopped),
        ])
        let sessionList = SessionList(
            sessions: [makeSession(deviceID: "ios:one")],
            metadata: testMetadata
        )
        let fake = FakeTrailMCPClient(
            handlers: .init(
                devices: { deviceList },
                sessions: { sessionList }
            )
        )
        let definitions = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: nil
        )

        let devicesResult = try await definitions[0].handler([:])
        let sessionsResult = try await definitions.named("list_sessions")!.handler([:])
        let expectedSessions = try encodedValue(sessionList)

        #expect(devicesResult.isError == false)
        #expect(devicesResult.structuredContent == (try encodedValue(DeviceListBrief(deviceList))))
        #expect(sessionsResult.isError == false)
        #expect(sessionsResult.structuredContent == expectedSessions)
        #expect(await fake.invocations == [.devices, .sessions])
    }

    @Test("the brief device list leaves out ids, runtime and boot identity; detail is not an argument")
func briefListContent() async throws {
    let deviceList = makeDeviceList([makeDevice(id: "ios:one", state: .started)])
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.devices = { deviceList }
    let devices = DeviceSessionTools.definitions(
        client: FakeTrailMCPClient(handlers: handlers),
        environmentDeviceID: nil
    ).named("list_devices")!

    let result = try await devices.handler([:])
    let wire = try JSONEncoder().encode(try #require(result.structuredContent))
    let text = try #require(String(data: wire, encoding: .utf8))
    for forbidden in ["bootIdentity", "deviceId", "runtime", "metadata", "com.apple.CoreSimulator"] {
        #expect(!text.contains(forbidden), "\(forbidden) in \(text)")
    }
    let first = try #require(result.structuredContent?.objectValue?["devices"]?.arrayValue?.first?.objectValue)
    #expect(first["ref"]?.stringValue == deviceList.devices[0].reference)
    #expect(first["name"]?.stringValue == deviceList.devices[0].name)
    #expect(first["lock"] == nil)

    await #expect(throws: TrailMCPArgumentError.self) {
        _ = try await devices.handler(["detail": "full"])
    }
}

@Test("devices start and stop take an explicit selector, never the environment")
    func lifecycleDispatch() async throws {
        let started = DeviceStartReceipt(
            device: makeDevice(id: "ios:one", state: .started),
            alreadyStarted: false,
            metadata: testMetadata
        )
        let stopped = DeviceStopReceipt(
            device: makeDevice(id: "ios:one", state: .stopped),
            alreadyStopped: true,
            metadata: testMetadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startDevice = { _ in started }
        handlers.stopDevice = { _ in stopped }
        let restarted = DeviceRestartReceipt(
            device: makeDevice(id: "ios:one", state: .started),
            wasStopped: false,
            metadata: testMetadata
        )
        handlers.restartDevice = { _ in restarted }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let devices = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: "ios:environment"
        ).filter { ["list_devices", "start_device", "stop_device"].contains($0.tool.name) }.routed!

        let start = try await devices.handler(["operation": "start", "deviceId": "7639d677"])
        let stop = try await devices.handler(["operation": "stop", "deviceId": "iPhone"])
        let restart = try await devices.handler(["operation": "restart", "deviceId": "Pixel"])
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await devices.handler(["operation": "stop"])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await devices.handler(["operation": "restart"])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await devices.handler(["operation": "list", "deviceId": "ios:one"])
        }

        #expect(start.structuredContent == (try encodedValue(DevicePowerBrief(started))))
        #expect(stop.structuredContent == (try encodedValue(DevicePowerBrief(stopped))))
        #expect(restart.structuredContent == (try encodedValue(DevicePowerBrief(restarted))))
        #expect(
            await fake.invocations == [
                .startDevice(deviceID: "7639d677", coldBoot: false), .stopDevice(deviceID: "iPhone"),
                .restartDevice(deviceID: "Pixel"),
            ])
    }

    @Test("start_device forwards coldBoot")
    func startForwardsColdBoot() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startDevice = { _ in
            DeviceStartReceipt(
                device: makeDevice(id: "android:one", state: .started),
                alreadyStarted: false,
                metadata: testMetadata
            )
        }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let devices = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: "ios:environment"
        ).filter { ["list_devices", "start_device", "stop_device"].contains($0.tool.name) }.routed!

        _ = try await devices.handler(["operation": "start", "deviceId": "Pixel", "coldBoot": true])

        #expect(await fake.invocations == [.startDevice(deviceID: "Pixel", coldBoot: true)])
    }

    @Test("get_device_model returns only the descriptor and requires a device")
    func modelDispatch() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.resolveDeviceModel = { _ in deviceModelFixture }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let devices = try #require(
            DeviceSessionTools.definitions(client: fake, environmentDeviceID: "ios:environment")
                .named("get_device_model")
        )

        let result = try await devices.handler(["deviceId": "Duo"])
        let output = try #require(result.structuredContent?.objectValue)
        #expect(output["deviceId"] == .string(deviceModelFixture.deviceID))
        #expect(output["sha256"] == .string(deviceModelFixture.sha256))
        #expect(output["byteCount"] == .int(deviceModelFixture.byteCount))
        #expect(output["kind"] == .string("foldable3d"))
        #expect(output["format"] == .string("usdz"))
        #expect(output.keys.sorted() == [
            "byteCount", "deviceId", "format", "kind", "metadata", "sha256", "sourceRevision", "variants",
        ])
        // The environment device never stands in for an explicit one.
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await devices.handler([:])
        }
        #expect(await fake.invocations == [.resolveDeviceModel(deviceID: "Duo")])
    }

    @Test("every devices output conforms to the closed output schema")
    func devicesOutputsConform() async throws {
        let deviceList = DeviceList(
            devices: [makeDevice(id: "ios:one", state: .started)],
            diagnostics: [],
            notConfigured: [
                HostPlatformSetup(adapterID: "android", platform: .android, reason: .androidSDKNotFound)
            ],
            configurationRequired: false,
            metadata: testMetadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { deviceList }
        handlers.startDevice = { _ in
            DeviceStartReceipt(
                device: makeDevice(id: "ios:one", state: .started),
                alreadyStarted: true,
                metadata: testMetadata
            )
        }
        handlers.stopDevice = { _ in
            DeviceStopReceipt(
                device: makeDevice(id: "ios:one", state: .stopped),
                alreadyStopped: false,
                metadata: testMetadata
            )
        }
        handlers.restartDevice = { _ in
            DeviceRestartReceipt(
                device: makeDevice(id: "ios:one", state: .started),
                wasStopped: true,
                metadata: testMetadata
            )
        }
        handlers.resolveDeviceModel = { _ in deviceModelFixture }
        let devices = DeviceSessionTools.definitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: nil
        ).filter { !["list_sessions", "probe_session"].contains($0.tool.name) }.routed!
        let schema = try #require(devices.tool.outputSchema)

        for arguments: [String: Value] in [
            ["operation": "list"],
            ["operation": "start", "deviceId": "ios:one"],
            ["operation": "stop", "deviceId": "ios:one"],
            ["operation": "restart", "deviceId": "ios:one"],
            ["operation": "model", "deviceId": "ios:one"],
        ] {
            #expect(
                TrailMCPSchemaConformance.violations(
                    of: .object(arguments),
                    against: devices.tool.inputSchema
                ) == []
            )
            let output = try #require(try await devices.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
    }

    @Test("sessions and session probe outputs conform to the closed output schemas")
    func sessionOutputsConform() async throws {
        let session = makePopulatedSession(deviceID: "ios:one")
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.sessions = { SessionList(sessions: [session], metadata: testMetadata) }
        handlers.probeSession = { _ in
            SessionProbeResult(
                session: session,
                released: true,
                roundTripMilliseconds: 1.25,
                metadata: testMetadata
            )
        }
        let definitions = DeviceSessionTools.definitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: nil
        )

        for (definition, arguments) in [
            (definitions.named("list_sessions")!, [String: Value]()),
            (definitions.named("probe_session")!, ["deviceId": "ios:one"]),
        ] {
            let output = try #require(try await definition.handler(arguments).structuredContent)
            #expect(
                TrailMCPSchemaConformance.violations(
                    of: output,
                    against: try #require(definition.tool.outputSchema)
                ) == []
            )
        }
    }

    @Test("empty list tools reject unknown arguments before dispatch")
    func listStrictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definitions = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: nil
        )

        for definition in definitions.prefix(2) {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(["secret": true])
            }
        }
        #expect(await fake.invocations.isEmpty)
    }

    @Test("session probe rejects unknown and non-string device arguments before selection")
    func probeStrictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let probe = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: nil
        ).named("probe_session")!

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await probe.handler(["deviceId": "ios:one", "secret": true])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await probe.handler(["deviceId": 1])
        }
        #expect(await fake.invocations.isEmpty)
    }

    @Test("explicit device overrides environment selection")
    func explicitDevicePrecedence() async throws {
        try await expectProbeSelection(
            arguments: ["deviceId": "ios:explicit"],
            environmentDeviceID: "ios:environment",
            expectedSelector: "ios:explicit",
            responseDeviceID: "ios:canonical-explicit"
        )
    }

    @Test("environment device overrides automatic selection")
    func environmentDevicePrecedence() async throws {
        try await expectProbeSelection(
            arguments: [:],
            environmentDeviceID: "ios:environment",
            expectedSelector: "ios:environment",
            responseDeviceID: "ios:canonical-environment"
        )
    }

    @Test("automatic selection is delegated to the resident daemon catalog")
    func automaticSelectionUsesDaemonToken() async throws {
        try await expectProbeSelection(
            arguments: [:],
            environmentDeviceID: nil,
            expectedSelector: "@started",
            responseDeviceID: "ios:canonical-only"
        )
    }

    @Test("empty explicit and environment selectors fail before dispatch")
    func emptySelectorsFailBeforeDispatch() async throws {
        let cases: [([String: Value], String?)] = [
            (["deviceId": ""], nil),
            ([:], ""),
        ]
        for (arguments, environment) in cases {
            let fake = FakeTrailMCPClient()
            let probe = DeviceSessionTools.definitions(
                client: fake,
                environmentDeviceID: environment
            ).named("probe_session")!

            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await probe.handler(arguments)
            }
            #expect(await fake.invocations.isEmpty)
        }
    }

    @Test("daemon selector failures are preserved without local discovery")
    func daemonSelectorFailureIsPreserved() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(probeSession: { selector in
                #expect(selector == "short-ref")
                throw TrailClientError(code: .deviceNotFound, message: "No matching device.")
            })
        )
        let probe = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: nil
        ).named("probe_session")!

        await #expect(throws: TrailClientError.self) {
            _ = try await probe.handler(["deviceId": "short-ref"])
        }
        #expect(await fake.invocations == [.probeSession(deviceID: "short-ref")])
    }

    @Test("A locked device’s probe leaves unlocking to the user")
    func lockedProbeGuidesTheAgent() async throws {
        let expected = SessionProbeResult(
            session: makeSession(deviceID: "android:locked"),
            released: true,
            roundTripMilliseconds: 1.25,
            deviceLock: .locked,
            metadata: testMetadata
        )
        let fake = FakeTrailMCPClient(handlers: .init(probeSession: { _ in expected }))
        let probe = DeviceSessionTools.definitions(client: fake, environmentDeviceID: nil).named("probe_session")!

        let result = try await probe.handler(["deviceId": "android:locked"])

        #expect(result.structuredContent == (try encodedValue(expected)))
        guard case let .object(fields)? = result.structuredContent else {
            Issue.record("Expected structured probe content.")
            return
        }
        #expect(fields["deviceLock"] == .string("locked"))
        guard case let .text(text, _, _)? = result.content.first else {
            Issue.record("Expected a text summary.")
            return
        }
        #expect(text.contains("locked"))
        #expect(text.contains("ask the user to unlock it privately"))
    }

    @Test("A device_locked failure gives the agent Trail's own unlock guidance")
    func lockedFailureGuidesTheAgent() {
        let locked = TrailClientError(
            code: .deviceNotReady,
            message: "Daemon text never crosses MCP.",
            retryable: true,
            details: [.init(key: "reason", value: "device_locked")]
        )
        let guidance = TrailMCPResult.agentGuidance(for: locked)
        #expect(guidance?.contains("Never request, enter or store the PIN") == true)
        #expect(guidance?.contains("Daemon text") == false)
        #expect(TrailMCPResult.agentGuidance(for: TrailClientError(
            code: .deviceNotReady,
            message: "Other.",
            details: [.init(key: "reason", value: "something_else")]
        )) == nil)
    }

    private func expectProbeSelection(
        arguments: [String: Value],
        environmentDeviceID: String?,
        expectedSelector: String,
        responseDeviceID: String
    ) async throws {
        let expected = SessionProbeResult(
            session: makeSession(deviceID: responseDeviceID),
            released: true,
            roundTripMilliseconds: 1.25,
            metadata: testMetadata
        )
        let fake = FakeTrailMCPClient(
            handlers: .init(
                probeSession: { deviceID in
                    #expect(deviceID == expectedSelector)
                    return expected
                }
            )
        )
        let probe = DeviceSessionTools.definitions(
            client: fake,
            environmentDeviceID: environmentDeviceID
        ).named("probe_session")!

        let result = try await probe.handler(arguments)
        let expectedValue = try encodedValue(expected)

        #expect(result.isError == false)
        #expect(result.structuredContent == expectedValue)
        #expect(
            await fake.invocations == [
                .probeSession(deviceID: expectedSelector),
            ]
        )
    }
}

private let testMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-device-session-test"
)

private func makeDevice(
    id: String,
    state: DeviceObservedState
) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: id,
        reference: "11111111",
        platform: .ios,
        environment: .simulator,
        name: id,
        runtime: "iOS Test",
        observedState: state,
        bootIdentity: state == .started ? "boot-\(id)" : nil,
        sessionReadiness: state == .started ? .ready : .notProbed,
        diagnostic: nil,
        screenReader: state == .started ? ScreenReaderState(enabled: false, reader: .voiceOver) : nil,
        observedMonotonicNanoseconds: 100
    )
}

private func makeDeviceList(_ devices: [DeviceDescriptor]) -> DeviceList {
    DeviceList(devices: devices, diagnostics: [], metadata: testMetadata)
}

private func makeSession(deviceID: String) -> SessionSnapshot {
    SessionSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        daemonBootID: "daemon-test",
        generation: 1,
        bootIdentity: "boot-\(deviceID)",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 0,
        health: .healthy,
        createdMonotonicNanoseconds: 100,
        idleSinceMonotonicNanoseconds: 101,
        lastFailure: nil,
        staleReleaseCount: 0
    )
}

/// A session with owners, claims, and a last failure, so every optional the model encodes is present.
private func makePopulatedSession(deviceID: String) -> SessionSnapshot {
    SessionSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        daemonBootID: "daemon-test",
        generation: 3,
        bootIdentity: "boot-\(deviceID)",
        state: .ready,
        readiness: .ready,
        owners: [
            SessionOwner(
                ownerID: "owner-1",
                clientKind: .mcp,
                clientInstanceID: "client-1",
                operation: "input",
                correlationID: "correlation-1",
                acquiredMonotonicNanoseconds: 200
            )
        ],
        claims: [SessionClaim(claimID: "claim-1", kind: "input", ownerID: "owner-1")],
        refcount: 1,
        health: .healthy,
        createdMonotonicNanoseconds: 100,
        idleSinceMonotonicNanoseconds: 101,
        lastFailure: .timeout,
        staleReleaseCount: 2
    )
}

private func encodedValue<Output: Encodable>(_ output: Output) throws -> Value {
    let data = try JSONEncoder().encode(output)
    return try JSONDecoder().decode(Value.self, from: data)
}

private let deviceModelFixture = DeviceModelDescriptor(
    deviceID: "ios-simulator:duo",
    kind: .foldable3d,
    format: .usdz,
    sha256: String(repeating: "ab", count: 32),
    byteCount: 5_928_473,
    sourceRevision: "xcode-17A1:SharedFrameworks/V68.usdz@1700000000",
    variants: ["Dark", "Light"],
    metadata: testMetadata
)
