import MCP
import Testing
import TrailClient

@testable import TrailMCP

/// D7 through MCP: `wait_for_element` takes the input tools' query
/// and reaches the client's element wait, never the fingerprint wait.
@Suite("TrailMCP element wait")
struct TrailMCPElementWaitToolTests {
    private static let deviceID = "ios:simulator-1"
    private static let applicationID = "com.example.Sample"

    @Test("mode element dispatches one element wait with the query, condition and strategy")
    func dispatchesElementWait() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForElement = { wait in
            Self.result(until: wait.condition.until)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(Self.definition(client: client))

        let result = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "applicationId": .string(Self.applicationID),
            "policy": ["mode": "element", "timeoutMilliseconds": 4_000, "pollIntervalMilliseconds": 200],
            "element": [
                "query": ["value": "Pagar", "role": "button"],
                "until": "hasText",
                "text": "Pagar R$ 10",
            ],
        ])

        #expect(result.isError == false)
        let structured = try #require(result.structuredContent?.objectValue)
        #expect(structured["terminal"] == "satisfied")
        #expect(structured["element"]?.objectValue?["state"] == "present")
        #expect(structured["synchronization"] == nil)
        #expect(await client.invocations.isEmpty)
        let waits = await client.elementWaits
        let wait = try #require(waits.first)
        #expect(waits.count == 1)
        #expect(wait.applicationID == Self.applicationID)
        #expect(wait.condition.until == .hasText)
        #expect(wait.condition.text == "Pagar R$ 10")
        #expect(wait.condition.query.value == "Pagar")
        #expect(wait.condition.query.role == .button)
        #expect(wait.timeoutMilliseconds == 4_000)
        #expect(wait.pollIntervalMilliseconds == 200)
    }

    @Test("an element wait never reads the remembered observation")
    func elementWaitIgnoresTheMemory() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForElement = { wait in Self.result(until: wait.condition.until) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let memory = TrailMCPObservationMemory()
        await memory.record(
            semantic: ObservationReference(
                snapshotID: "s", deviceID: Self.deviceID, applicationID: Self.applicationID,
                sessionID: "session", generation: 1, mutationSequence: 1,
                semanticFingerprint: String(repeating: "a", count: 64)),
            visual: nil,
            deviceSelector: Self.deviceID
        )
        let definition = try #require(
            legacySynchronizationDefinitions(
                client: client, environmentDeviceID: nil, observations: memory
            ).first)

        let result = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "applicationId": .string(Self.applicationID),
            "policy": ["mode": "element"],
            "element": ["query": ["value": "Pagar"], "until": "appears"],
        ])

        #expect(result.isError == false)
        // The element wait has no baseline parameter at all, and no fingerprint wait ran.
        #expect(await client.invocations.isEmpty)
        #expect(await client.elementWaits.count == 1)
    }

    @Test("An omitted app reaches the runtime in one wait")
    func implicitApp() async throws {
        let client = FakeTrailMCPClient(handlers: .init(waitForElement: { Self.result(until: $0.condition.until) }))
        let tool = try #require(Self.definition(client: client))
        _ = try await tool.handler([
            "policy": ["mode": "element"],
            "element": ["query": ["value": "Go"], "until": "appears"],
        ])
        let waits = await client.elementWaits
        #expect(waits.map(\.applicationID) == [nil])
    }

    @Test("An element and element mode must occur together")
    func refusesMismatches() async throws {
        let definition = try #require(Self.definition(client: FakeTrailMCPClient()))
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "applicationId": .string(Self.applicationID),
                "policy": ["mode": "settled"],
                "element": ["query": ["value": "Go"], "until": "appears"],
            ])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "applicationId": .string(Self.applicationID),
                "policy": ["mode": "element"],
            ])
        }
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler([
                "applicationId": .string(Self.applicationID),
                "policy": ["mode": "element"],
                "element": ["query": ["value": "Go", "label": "Go"], "until": "appears"],
            ])
        }
    }

    @Test("wait_for_element offers the element condition; the input tools' completion does not offer element mode")
    func schemas() throws {
        let tools = SynchronizationTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
        let wait = try #require(tools.first { $0.tool.name == "wait_for_element" })
        let properties = try #require(wait.tool.inputSchema.objectValue?["properties"]?.objectValue)
        let until = try #require(properties["until"]?.objectValue?["enum"]?.arrayValue)
        #expect(until == ["appears", "disappears", "actionable", "hasText"])
        // Text like the CLI's argument, or the closed query object.
        let query = try #require(properties["query"]?.objectValue?["anyOf"]?.arrayValue)
        #expect(query.first?.objectValue?["type"] == "string")
        #expect(query.last?.objectValue?["additionalProperties"] == false)
        #expect(wait.tool.inputSchema.objectValue?["required"] == ["query", "until"])

        let input = try #require(InputTool.definitions(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil
        ).first)
        let completion = try #require(
            input.tool.inputSchema.objectValue?["properties"]?.objectValue?["completion"]?.objectValue
        )
        let modes = try #require(
            completion["properties"]?.objectValue?["mode"]?.objectValue?["enum"]?.arrayValue
        )
        #expect(!modes.contains("element"))
    }

    private static func definition(client: any TrailMCPClient) -> TrailMCPToolDefinition? {
        legacySynchronizationDefinitions(client: client, environmentDeviceID: nil).first
    }

    private static func result(until: ElementWaitUntil) -> SynchronizationWaitResult {
        SynchronizationWaitResult(
            synchronization: SynchronizationResult(
                mode: .element,
                signal: .semantic,
                terminal: .satisfied,
                changed: true,
                observationCount: 2,
                timing: SynchronizationTiming(
                    firstChangeNanoseconds: nil,
                    settleNanoseconds: nil,
                    totalNanoseconds: 200_000_000
                ),
                element: ElementWaitOutcome(
                    until: until,
                    satisfied: true,
                    state: .present,
                    matchedBy: .exact,
                    textMatchedBy: .exact,
                    candidateCount: 1,
                    element: ElementWaitElement(
                        label: "Pagar",
                        value: "Pagar R$ 10",
                        role: .button,
                        enabled: true,
                        onScreen: true
                    )
                )
            ),
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "correlation-element")
        )
    }
}
