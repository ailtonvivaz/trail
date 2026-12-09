import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP synchronization tool")
struct TrailMCPSynchronizationToolTests {
    @Test("three tools, one per mode: closed schemas, read-only closed-world annotations")
    func schemaAndAnnotations() throws {
        let definitions = SynchronizationTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        #expect(definitions.map(\.tool.name) == ["wait_for_screen_change", "wait_for_settled", "wait_for_element"])
        for definition in definitions {
            let input = try #require(definition.tool.inputSchema.objectValue)
            let properties = try #require(input["properties"]?.objectValue)
            let output = try #require(definition.tool.outputSchema?.objectValue)

            #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
            #expect(input["additionalProperties"] == false)
            // The tool name says the mode: no policy object, no mode to fill.
            #expect(properties["policy"] == nil)
            #expect(properties["mode"] == nil)
            // One closed shape: the brief (no detail).
            #expect(output["anyOf"] == nil)
            #expect(output["additionalProperties"] == false)
            // The agent no longer carries a reference between calls.
            #expect(properties["baseline"] == nil)
            #expect(properties["visualBaseline"] == nil)
            #expect(properties["detail"] == nil)
            #expect(properties["format"] != nil)
            #expect(definition.tool.annotations.readOnlyHint == true)
            #expect(definition.tool.annotations.destructiveHint == false)
            #expect(definition.tool.annotations.idempotentHint == false)
            #expect(definition.tool.annotations.openWorldHint == false)
        }
        let settled = try #require(definitions.first { $0.tool.name == "wait_for_settled" })
        let settledProperties = try #require(settled.tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(settledProperties["quietWindowMilliseconds"] != nil)
        let change = try #require(definitions.first { $0.tool.name == "wait_for_screen_change" })
        #expect(change.tool.inputSchema.objectValue?["properties"]?.objectValue?["quietWindowMilliseconds"] == nil)
    }

    @Test(
        "semantic, visual, and combined policies dispatch exactly once",
        arguments: WaitSignalCase.allCases
    )
    func dispatchesPublicSynchronizationContract(_ testCase: WaitSignalCase) async throws {
        let expected = try testCase.expectedInvocation
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, policy, baseline, visualBaseline in
            sampleWaitResult(
                policy: policy,
                terminal: .settled,
                failureCode: nil,
                baseline: baseline,
                visualBaseline: visualBaseline
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(makeDefinition(client: client))

        let result = try await definition.handler(try testCase.arguments)
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(result.isError == false)
        #expect(structured["terminal"] == "settled")
        #expect(await client.invocations == [expected])
    }

    @Test("a fully populated wait result conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, _, _, _ in
            SynchronizationWaitResult(
                synchronization: TrailMCPConformanceFixtures.fullSynchronizationResult(
                    deviceID: deviceID,
                    applicationID: applicationID
                ),
                metadata: TrailMCPConformanceFixtures.metadata
            )
        }
        let definition = try #require(makeDefinition(client: FakeTrailMCPClient(handlers: handlers)))

        let schema = try #require(definition.tool.outputSchema)
        for format in ["compact", "full"] {
            let output = try #require(
                try await definition.handler([
                    "deviceId": .string(deviceID),
                    "applicationId": .string(applicationID),
                    "policy": ["mode": "settled"],
                    "format": .string(format),
                ]).structuredContent)

            #expect(
                TrailMCPSchemaConformance.violations(of: output, against: schema) == [],
                "format \(format)"
            )
        }
    }

    @Test("brief answers terminal, changed and the screen as lines; baseline is not an argument")
    func briefAnswer() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, _, _, _ in
            SynchronizationWaitResult(
                synchronization: TrailMCPConformanceFixtures.fullSynchronizationResult(
                    deviceID: deviceID,
                    applicationID: applicationID
                ),
                metadata: TrailMCPConformanceFixtures.metadata
            )
        }
        let definition = try #require(makeDefinition(client: FakeTrailMCPClient(handlers: handlers)))
        let arguments: [String: Value] = [
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": ["mode": "settled"],
        ]

        let brief = try #require(try await definition.handler(arguments).structuredContent?.objectValue)
        #expect(brief["terminal"] != nil)
        #expect(brief["changed"] != nil)
        #expect(brief["synchronization"] == nil)
        #expect(brief["metadata"] == nil)
        #expect(brief["screen"]?.objectValue?["lines"]?.arrayValue?.isEmpty == false)

        var withFullFormat = arguments
        withFullFormat["format"] = "full"
        let elements = try #require(
            try await definition.handler(withFullFormat).structuredContent?.objectValue)
        #expect(elements["screen"]?.objectValue?["elements"] != nil)
        #expect(elements["screen"]?.objectValue?["lines"] == nil)

        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: baseline.")) {
            _ = try await definition.handler(arguments.merging(["baseline": [:]]) { $1 })
        }
        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: visualBaseline.")) {
            _ = try await definition.handler(arguments.merging(["visualBaseline": [:]]) { $1 })
        }
    }

    @Test("change without a stored observation says to read the screen first")
    func changeWithoutObservationIsRefused() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(makeDefinition(client: client))

        await #expect(throws: TrailMCPArgumentError(message: SynchronizationTool.noObservationGuidance)) {
            _ = try await definition.handler([
                "deviceId": .string(deviceID),
                "applicationId": .string(applicationID),
                "policy": semanticPolicyArguments,
            ])
        }
        #expect(await client.invocations.isEmpty)
        #expect(SynchronizationTool.noObservationGuidance.contains("snapshot"))
    }

    @Test("change waits from the observation the server stored for that device and application")
    func changeUsesTheStoredObservation() async throws {
        let policy = try semanticPolicy()
        let memory = TrailMCPObservationMemory()
        await memory.record(
            semantic: semanticBaseline, visual: visualBaseline, deviceSelector: deviceID)
        // Another application on the same device must not leak into this wait.
        await memory.record(
            semantic: otherApplicationBaseline, visual: nil, deviceSelector: deviceID)
        let client = FakeTrailMCPClient(handlers: echoingWaitHandlers(terminal: .changed))
        let definition = try #require(makeDefinition(client: client, memory: memory))

        _ = try await definition.handler([
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": semanticPolicyArguments,
        ])

        #expect(await client.invocations == [
            .waitForSynchronization(
                deviceID: deviceID,
                applicationID: applicationID,
                policy: policy,
                baseline: semanticBaseline,
                visualBaseline: visualBaseline
            ),
        ])
    }

    @Test("a wait that delivers a screen becomes the next baseline")
    func waitRecordsItsScreen() async throws {
        let memory = TrailMCPObservationMemory()
        await memory.record(semantic: semanticBaseline, visual: nil, deviceSelector: deviceID)
        let delivered = TrailMCPConformanceFixtures.fullSynchronizationResult(
            deviceID: deviceID, applicationID: applicationID)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, _, _, _ in
            SynchronizationWaitResult(
                synchronization: delivered, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try #require(
            makeDefinition(client: FakeTrailMCPClient(handlers: handlers), memory: memory))

        _ = try await definition.handler([
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": semanticPolicyArguments,
        ])

        let stored = await memory.lastObservation(deviceID: deviceID, applicationID: applicationID)
        #expect(stored?.semantic == delivered.terminalSnapshot?.reference)
        #expect(stored?.visual == delivered.terminalVisualObservation)
    }

    @Test("settled never reads the memory")
    func settledIgnoresTheMemory() async throws {
        let memory = TrailMCPObservationMemory()
        await memory.record(
            semantic: semanticBaseline, visual: visualBaseline, deviceSelector: deviceID)
        let client = FakeTrailMCPClient(handlers: echoingWaitHandlers(terminal: .settled))
        let definition = try #require(makeDefinition(client: client, memory: memory))

        _ = try await definition.handler([
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": ["mode": "settled"],
        ])

        #expect(await client.invocations == [
            .waitForSynchronization(
                deviceID: deviceID,
                applicationID: applicationID,
                policy: try InputCompletionPolicy(mode: .settled, applicationID: applicationID),
                baseline: nil,
                visualBaseline: nil
            ),
        ])
    }

    @Test("an agent-minimal wait takes the CLI defaults and the top-level application")
    func minimalPolicyTakesClientDefaults() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, policy, baseline, visualBaseline in
            sampleWaitResult(
                policy: policy,
                terminal: .settled,
                failureCode: nil,
                baseline: baseline,
                visualBaseline: visualBaseline
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(makeDefinition(client: client))

        let result = try await definition.handler([
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": ["mode": "settled"],
        ])

        #expect(result.isError == false)
        #expect(await client.invocations == [
            .waitForSynchronization(
                deviceID: deviceID,
                applicationID: applicationID,
                policy: try InputCompletionPolicy(mode: .settled, applicationID: applicationID),
                baseline: nil,
                visualBaseline: nil
            ),
        ])
    }

    @Test("the waits take no policy, mode or element object: the tool name says it")
    func rejectsPolicyAndMode() async throws {
        let client = FakeTrailMCPClient()
        let tools = SynchronizationTool.definitions(client: client, environmentDeviceID: nil)
        let settled = try #require(tools.first { $0.tool.name == "wait_for_settled" })

        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: policy.")) {
            _ = try await settled.handler([
                "deviceId": .string(deviceID),
                "policy": ["mode": "settled"],
            ])
        }
        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: mode.")) {
            _ = try await settled.handler(["deviceId": .string(deviceID), "mode": "dispatch"])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("terminal timeout remains a successful structured Runtime result")
    func preservesTerminalTimeout() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, policy, baseline, visualBaseline in
            sampleWaitResult(
                policy: policy,
                terminal: .timedOut,
                failureCode: .timeout,
                baseline: baseline,
                visualBaseline: visualBaseline
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(makeDefinition(client: client))

        let result = try await definition.handler([
            "deviceId": .string(deviceID),
            "applicationId": .string(applicationID),
            "policy": ["mode": "settled"],
        ])
        let structured = try #require(result.structuredContent?.objectValue)

        #expect(result.isError == false)
        #expect(structured["terminal"] == "timedOut")
        #expect(structured["failureCode"] == "timeout")
    }

    @Test("client timeout errors propagate to the server error mapper")
    func propagatesThrownTimeout() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, _, _, _ in
            throw TrailClientError(code: .timeout, message: "The wait expired.")
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(makeDefinition(client: client))

        do {
            _ = try await definition.handler(WaitSignalCase.semantic.arguments)
            Issue.record("Expected TrailClientError")
        } catch let error as TrailClientError {
            #expect(error.code == .timeout)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("cancellation reaches the pending TrailClient call")
    func propagatesCancellation() async throws {
        let started = StartSignal()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, _, _, _ in
            await started.signal()
            try await Task.sleep(for: .seconds(60))
            throw FakeTrailMCPClientError.unimplemented
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(makeDefinition(client: client))
        let operation = Task {
            try await definition.handler(WaitSignalCase.semantic.arguments)
        }

        await started.wait()
        operation.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await operation.value
        }
        #expect(await client.invocations.count == 1)
    }
}

enum WaitSignalCase: String, CaseIterable, Sendable {
    case semantic
    case visual
    case combined

    var signal: SynchronizationSignal {
        switch self {
        case .semantic: .semantic
        case .visual: .visual
        case .combined: .semanticAndVisual
        }
    }

    var policy: InputCompletionPolicy {
        get throws {
            try InputCompletionPolicy(
                mode: .settled,
                signal: signal,
                applicationID: signal.includesSemantic ? applicationID : nil,
                timeoutMilliseconds: 2_000,
                pollIntervalMilliseconds: 50,
                quietWindowMilliseconds: 200,
                visualDifferenceThresholdPermille: 42
            )
        }
    }

    var arguments: [String: Value] {
        get throws {
            var arguments: [String: Value] = [
                "deviceId": .string(deviceID),
                "policy": [
                    "mode": "settled",
                    "signal": .string(signal.rawValue),
                    "timeoutMilliseconds": 2_000,
                    "pollIntervalMilliseconds": 50,
                    "quietWindowMilliseconds": 200,
                    "visualDifferenceThresholdPermille": 42,
                ],
            ]
            if signal.includesSemantic {
                arguments["applicationId"] = .string(applicationID)
            }
            return arguments
        }
    }

    var expectedInvocation: FakeTrailMCPClient.Invocation {
        get throws {
            .waitForSynchronization(
                deviceID: deviceID,
                applicationID: signal.includesSemantic ? applicationID : nil,
                policy: try policy,
                baseline: nil,
                visualBaseline: nil
            )
        }
    }
}

private actor StartSignal {
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        started = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}

private let deviceID = "ios:simulator-1"
private let applicationID = "com.example.Sample"

private let semanticBaseline = ObservationReference(
    snapshotID: "snapshot-1",
    deviceID: deviceID,
    applicationID: applicationID,
    sessionID: "session-1",
    generation: 7,
    mutationSequence: 11,
    semanticFingerprint: String(repeating: "a", count: 64)
)

private let visualBaseline = VisualObservationReference(
    deviceID: deviceID,
    sessionID: "session-1",
    generation: 7,
    mutationSequence: 11,
    epoch: 2,
    sequence: 5,
    fingerprint: String(repeating: "b", count: 64)
)

private let otherApplicationBaseline = ObservationReference(
    snapshotID: "snapshot-2",
    deviceID: deviceID,
    applicationID: "com.example.Other",
    sessionID: "session-1",
    generation: 8,
    mutationSequence: 12,
    semanticFingerprint: String(repeating: "c", count: 64)
)

private func makeDefinition(
    client: any TrailMCPClient,
    memory: TrailMCPObservationMemory = TrailMCPObservationMemory()
) -> TrailMCPToolDefinition? {
    legacySynchronizationDefinitions(
        client: client,
        environmentDeviceID: nil,
        observations: memory
    ).first
}

/// A fake wait that answers with the references it was given, as the daemon does.
private func echoingWaitHandlers(terminal: SynchronizationTerminal) -> FakeTrailMCPClient.Handlers {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.waitForSynchronization = { _, _, policy, baseline, visualBaseline in
        sampleWaitResult(
            policy: policy,
            terminal: terminal,
            failureCode: nil,
            baseline: baseline,
            visualBaseline: visualBaseline
        )
    }
    return handlers
}

/// What an agent writes for a semantic change wait; the application lives at the top level.
private let semanticPolicyArguments: Value = [
    "mode": "change",
    "signal": "semantic",
    "timeoutMilliseconds": 2_000,
    "pollIntervalMilliseconds": 50,
]

private func semanticPolicy() throws -> InputCompletionPolicy {
    try InputCompletionPolicy(
        mode: .change,
        signal: .semantic,
        applicationID: applicationID,
        timeoutMilliseconds: 2_000,
        pollIntervalMilliseconds: 50
    )
}

private func sampleWaitResult(
    policy: InputCompletionPolicy,
    terminal: SynchronizationTerminal,
    failureCode: TrailClientErrorCode?,
    baseline: ObservationReference?,
    visualBaseline: VisualObservationReference?
) -> SynchronizationWaitResult {
    SynchronizationWaitResult(
        synchronization: SynchronizationResult(
            mode: policy.mode,
            signal: policy.signal,
            terminal: terminal,
            changed: terminal == .changed || terminal == .settled,
            observationCount: 3,
            baseline: baseline,
            terminalSnapshot: nil,
            visualBaseline: visualBaseline,
            terminalVisualObservation: visualBaseline,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: 10,
                settleNanoseconds: 20,
                totalNanoseconds: 30
            ),
            failureCode: failureCode
        ),
        metadata: ResponseMetadata(
            protocolVersion: .current,
            correlationID: "correlation-sync"
        )
    )
}
