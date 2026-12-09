import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP logs tool")
struct TrailMCPLogsToolTests {
    @Test("schema is closed, explicit, and read-only")
    func schemaContract() throws {
        let definition = try #require(
            LogsTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil).first
        )

        #expect(definition.tool.name == "get_logs")
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == true)
        #expect(definition.tool.annotations.openWorldHint == false)

        let input = try schemaObject(definition.tool.inputSchema)
        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(input["additionalProperties"] == false)
        #expect(input["required"] == ["scope"])
        #expect(
            try #require(input["properties"]?.objectValue).keys.sorted() == [
                "applicationId",
                "deviceId",
                "limit",
                "lookbackSeconds",
                "scope",
                "source",
            ]
        )

        let output = try schemaObject(try #require(definition.tool.outputSchema))
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(output["additionalProperties"] == false)
        let properties = try #require(output["properties"]?.objectValue)
        let entries = try schemaObject(try #require(properties["entries"]))
        #expect(
            try schemaObject(try #require(entries["items"]))["additionalProperties"] == false
        )
        let diagnostics = try schemaObject(try #require(properties["diagnostics"]))
        let diagnostic = try schemaObject(try #require(diagnostics["items"]))
        #expect(diagnostic["additionalProperties"] == false)
        #expect(diagnostic["required"] == ["code", "message", "fields"])
    }

    @Test("defaults and explicit bounds each dispatch exactly once")
    func defaultsAndExactDispatch() async throws {
        let expected = logBackfillFixture()
        let fake = FakeTrailMCPClient(
            handlers: .init(readLogBackfill: { _, _, _, _, _ in expected })
        )
        let definition = try #require(
            LogsTool.definitions(client: fake, environmentDeviceID: "ios:environment").first
        )

        let defaultResult = try await definition.handler(["scope": "device"])
        let explicitResult = try await definition.handler([
            "deviceId": "ios:explicit",
            "scope": "application",
            "applicationId": "dev.trail.Sample",
            "limit": 41,
            "lookbackSeconds": 12,
        ])
        let expectedValue = try Value(expected)

        #expect(defaultResult.structuredContent == expectedValue)
        #expect(explicitResult.structuredContent == expectedValue)
        #expect(
            await fake.invocations == [
                .readLogBackfill(
                    deviceID: "ios:environment",
                    scope: .device,
                    applicationID: nil,
                    limit: 50,
                    lookbackSeconds: 30
                ),
                .readLogBackfill(
                    deviceID: "ios:explicit",
                    scope: .application,
                    applicationID: "dev.trail.Sample",
                    limit: 41,
                    lookbackSeconds: 12
                ),
            ]
        )
    }

    @Test("output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(readLogBackfill: { _, _, _, _, _ in logBackfillFixture() })
        )
        let definition = try #require(
            LogsTool.definitions(client: fake, environmentDeviceID: "ios:environment").first
        )

        let output = try #require(
            try await definition.handler(["scope": "application", "applicationId": "dev.trail.Sample"])
                .structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("structural failures occur before dispatch")
    func strictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try #require(
            LogsTool.definitions(client: fake, environmentDeviceID: nil).first
        )
        let invalidArguments: [[String: Value]] = [
            [:],
            ["scope": "stream"],
            ["scope": "device", "limit": "many"],
            ["scope": "device", "filter": "secret"],
        ]

        for arguments in invalidArguments {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await definition.handler(arguments)
            }
        }
        #expect(await fake.invocations.isEmpty)
    }

    @Test("semantic validation remains in TrailClient")
    func semanticValidationIsDelegated() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(readLogBackfill: { _, _, _, _, _ in
                throw TrailClientError(code: .invalidArgument, message: "Invalid bounds.")
            })
        )
        let definition = try #require(
            LogsTool.definitions(client: fake, environmentDeviceID: nil).first
        )

        await #expect(throws: TrailClientError.self) {
            _ = try await definition.handler([
                "scope": "device",
                "applicationId": "semantically-invalid-for-device-scope",
                "limit": 0,
                "lookbackSeconds": 0,
            ])
        }
        #expect(
            await fake.invocations == [
                .readLogBackfill(
                    deviceID: "@started",
                    scope: .device,
                    applicationID: "semantically-invalid-for-device-scope",
                    limit: 0,
                    lookbackSeconds: 0
                )
            ]
        )
    }

    private func schemaObject(_ value: Value) throws -> [String: Value] {
        try #require(value.objectValue)
    }
}

private func logBackfillFixture() -> LogBackfillResult {
    LogBackfillResult(
        deviceID: "ios:canonical",
        sessionID: "session-logs",
        generation: 2,
        scope: .application,
        applicationID: "dev.trail.Sample",
        limit: 41,
        lookbackSeconds: 12,
        entries: [
            LogEntry(
                raw: "2026-08-03 sample",
                sourceTimestamp: "2026-08-03T10:00:00Z",
                sourceLevel: "info",
                severity: .info,
                message: "sample",
                tag: "Trail",
                process: "Sample",
                subsystem: "dev.trail.Sample",
                category: "test",
                processID: 42,
                threadID: 7
            )
        ],
        truncated: false,
        droppedLineCount: 0,
        diagnostics: [
            SafeDiagnostic(
                code: "logs_sample",
                message: "Sample diagnostic.",
                fields: [.init(key: "scope", value: "application")]
            )
        ],
        metadata: logsMetadata
    )
}

private let logsMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-logs"
)
