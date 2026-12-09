import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP tool capability discovery")
struct TrailMCPToolCapabilitiesToolTests {
    @Test("schema is closed, exact, and read-only")
    func schemaContract() throws {
        let definition = try #require(
            ToolCapabilitiesTool.definitions(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil
            ).first
        )

        #expect(definition.tool.name == "list_capabilities")
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == true)
        #expect(definition.tool.annotations.openWorldHint == false)

        let input = try schemaObject(definition.tool.inputSchema)
        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(input["additionalProperties"] == false)
        #expect(try #require(input["properties"]?.objectValue).keys.sorted() == ["deviceId"])

        let output = try schemaObject(try #require(definition.tool.outputSchema))
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(output["additionalProperties"] == false)
        #expect(
            output["required"] == [
                "providerId",
                "deviceId",
                "sessionId",
                "generation",
                "capabilities",
                "metadata",
            ]
        )

        let properties = try #require(output["properties"]?.objectValue)
        let capabilities = try schemaObject(try #require(properties["capabilities"]))
        let capability = try schemaObject(try #require(capabilities["items"]))
        #expect(capability["additionalProperties"] == false)
        #expect(capability["required"] == ["capabilityId", "status", "operations"])

        let capabilityProperties = try #require(capability["properties"]?.objectValue)
        let operations = try schemaObject(try #require(capabilityProperties["operations"]))
        let operation = try schemaObject(try #require(operations["items"]))
        #expect(operation["additionalProperties"] == false)
        #expect(operation["required"] == ["operationId", "status"])

        let diagnostic = try schemaObject(try #require(capabilityProperties["diagnostic"]))
        #expect(diagnostic["additionalProperties"] == false)
        #expect(diagnostic["required"] == ["code", "message", "fields"])
        let diagnosticProperties = try #require(diagnostic["properties"]?.objectValue)
        let fields = try schemaObject(try #require(diagnosticProperties["fields"]))
        #expect(
            try schemaObject(try #require(fields["items"]))["additionalProperties"] == false
        )
    }

    @Test("dispatches once to the selected device and preserves the public report")
    func exactDispatch() async throws {
        let expected = capabilityReportFixture()
        let fake = FakeTrailMCPClient(
            handlers: .init(toolCapabilities: { _ in expected })
        )
        let definition = try #require(
            ToolCapabilitiesTool.definitions(
                client: fake,
                environmentDeviceID: "ios:environment"
            ).first
        )

        let result = try await definition.handler(["deviceId": "ios:explicit"])
        var expectedFields = try #require(try Value(expected).objectValue)
        var actualFields = try #require(result.structuredContent?.objectValue)

        #expect(result.isError == false)
        // The toolsets ride beside the report; the report itself is untouched.
        let toolsets = try #require(actualFields.removeValue(forKey: "toolsets")?.arrayValue)
        #expect(toolsets.count == TrailToolset.allCases.count)
        #expect(toolsets.first?.objectValue?["id"] == .string("basic"))
        #expect(toolsets.first?.objectValue?["enabled"] == .bool(true))
        #expect(toolsets.last?.objectValue?["enabled"] == .bool(false))
        #expect(actualFields.removeValue(forKey: "howToEnable") == .string(TrailMCPToolsets.howToEnable))
        expectedFields["toolsets"] = nil
        #expect(actualFields == expectedFields)
        #expect(
            await fake.invocations == [
                .toolCapabilities(deviceID: "ios:explicit")
            ]
        )
    }

    @Test("output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(toolCapabilities: { _ in capabilityReportFixture() })
        )
        let definition = try #require(
            ToolCapabilitiesTool.definitions(
                client: fake,
                environmentDeviceID: "ios:environment"
            ).first
        )

        let output = try #require(try await definition.handler([:]).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("invalid arguments fail before device selection or dispatch")
    func strictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try #require(
            ToolCapabilitiesTool.definitions(client: fake, environmentDeviceID: nil).first
        )

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(["deviceId": 1])
        }
        await #expect(
            throws: TrailMCPArgumentError(message: "Unknown argument: token."),
            performing: {
                _ = try await definition.handler(["token": "secret"])
            }
        )
        #expect(await fake.invocations.isEmpty)
    }

    @Test("capability unavailability is delegated once without fallback")
    func unavailableIsDelegated() async throws {
        let expectedError = TrailClientError(
            code: .capabilityUnavailable,
            message: "Unavailable.",
            retryable: true,
            correlationID: "capability-correlation"
        )
        let fake = FakeTrailMCPClient(
            handlers: .init(toolCapabilities: { _ in throw expectedError })
        )
        let definition = try #require(
            ToolCapabilitiesTool.definitions(client: fake, environmentDeviceID: nil).first
        )

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler([:])
        }
        #expect(
            await fake.invocations == [
                .toolCapabilities(deviceID: "@started")
            ]
        )
    }

    private func schemaObject(_ value: Value) throws -> [String: Value] {
        try #require(value.objectValue)
    }
}

func capabilityReportFixture() -> ToolCapabilityReport {
    let unavailable = SafeDiagnostic(
        code: "logs_follow_unavailable",
        message: "Only finite backfill is available.",
        fields: [.init(key: "operation", value: "follow")]
    )
    return ToolCapabilityReport(
        providerID: "ios-simulator-tools",
        deviceID: "ios:canonical",
        sessionID: "session-capabilities",
        generation: 3,
        capabilities: [
            ToolCapabilityAvailability(
                capabilityID: .logs,
                status: .degraded,
                operations: [
                    ToolOperationAvailability(operationID: "backfill", status: .ready),
                    ToolOperationAvailability(
                        operationID: "follow",
                        status: .unavailable,
                        diagnostic: unavailable
                    ),
                ],
                diagnostic: unavailable
            )
        ],
        metadata: toolCapabilitiesMetadata
    )
}

private let toolCapabilitiesMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-basic-domains"
)
