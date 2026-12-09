import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP logs export tool")
struct TrailMCPLogsExportToolTests {
    private func exportDefinition(
        client: FakeTrailMCPClient = FakeTrailMCPClient(),
        environmentDeviceID: String? = nil
    ) throws -> TrailMCPToolDefinition {
        try #require(
            LogsTool.definitions(client: client, environmentDeviceID: environmentDeviceID)
                .first { $0.tool.name == "export_logs" }
        )
    }

    @Test("it is its own tool: changing, not destructive, not idempotent, and get_logs stays read-only")
    func annotations() throws {
        let definition = try exportDefinition()
        #expect(definition.tool.annotations.readOnlyHint == false)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == false)
        #expect(definition.tool.annotations.openWorldHint == false)
        let logs = try #require(
            LogsTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
                .first { $0.tool.name == "get_logs" }
        )
        #expect(logs.tool.annotations.readOnlyHint == true)
    }

    @Test("the schemas are closed and ask for an absolute destination")
    func schemas() throws {
        let definition = try exportDefinition()
        let input = try #require(definition.tool.inputSchema.objectValue)
        #expect(input["additionalProperties"] == false)
        #expect(input["required"] == ["destinationDirectory"])
        #expect(
            try #require(input["properties"]?.objectValue).keys.sorted() == [
                "destinationDirectory", "deviceId", "lookbackSeconds",
            ]
        )
        let schema = try #require(definition.tool.outputSchema)
        let output = try #require(schema.objectValue)
        #expect(output["additionalProperties"] == false)
        #expect(
            try #require(output["properties"]?.objectValue).keys.sorted() == [
                "bytes", "durationMilliseconds", "metadata", "path",
            ]
        )
    }

    @Test("default and explicit devices dispatch exactly once each, with the same facts as the CLI")
    func dispatch() async throws {
        let expected = archiveFixture()
        let fake = FakeTrailMCPClient(handlers: .init(exportLogArchive: { _, _, _ in expected }))
        let definition = try exportDefinition(client: fake, environmentDeviceID: "ios:environment")

        let defaultResult = try await definition.handler(["destinationDirectory": "/tmp/archives"])
        let explicitResult = try await definition.handler([
            "deviceId": "ios:explicit",
            "lookbackSeconds": 90,
            "destinationDirectory": "/tmp/archives",
        ])

        let expectedValue = try Value(expected)
        #expect(defaultResult.structuredContent == expectedValue)
        #expect(explicitResult.structuredContent == expectedValue)
        #expect(
            await fake.invocations == [
                .exportLogArchive(deviceID: "ios:environment", lookbackSeconds: nil, destinationDirectory: "/tmp/archives"),
                .exportLogArchive(deviceID: "ios:explicit", lookbackSeconds: 90, destinationDirectory: "/tmp/archives"),
            ]
        )
    }

    @Test("the output conforms to its closed schema and the text stays short")
    func outputConforms() async throws {
        let fake = FakeTrailMCPClient(handlers: .init(exportLogArchive: { _, _, _ in archiveFixture() }))
        let definition = try exportDefinition(client: fake, environmentDeviceID: "ios:environment")
        let result = try await definition.handler(["destinationDirectory": "/tmp/archives"])
        let output = try #require(result.structuredContent)
        let schema = try #require(definition.tool.outputSchema)
        let violations = TrailMCPSchemaConformance.violations(of: output, against: schema)
        #expect(violations.isEmpty, "\(violations)")
        #expect(output.objectValue?["path"] == "/tmp/archives/device-x.logarchive")
        #expect(output.objectValue?["bytes"] == 3_145_728)
    }

    @Test("a missing destination and unknown fields fail before dispatch")
    func strictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try exportDefinition(client: fake)
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler([:])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(["destinationDirectory": "/tmp/a", "compress": true])
        }
        #expect(await fake.invocations.isEmpty)
    }

    @Test("get_logs accepts the coverageStart a physical iPhone's backfill carries")
    func backfillCoverageStartConforms() async throws {
        let result = LogBackfillResult(
            deviceID: "ios:phone",
            sessionID: "session-logs",
            generation: 1,
            scope: .device,
            limit: 10,
            lookbackSeconds: 300,
            entries: [],
            truncated: false,
            droppedLineCount: 0,
            diagnostics: [SafeDiagnostic(code: "ios_device_log_backfill_partial", message: "Partial.")],
            coverageStart: Date(timeIntervalSince1970: 1_764_000_000),
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "mcp-logs")
        )
        let fake = FakeTrailMCPClient(handlers: .init(readLogBackfill: { _, _, _, _, _ in result }))
        let definition = try #require(
            LogsTool.definitions(client: fake, environmentDeviceID: "ios:phone").first { $0.tool.name == "get_logs" }
        )
        let output = try #require(try await definition.handler(["scope": "device"]).structuredContent)
        #expect(output.objectValue?["coverageStart"] != nil)
        let outputSchema = try #require(definition.tool.outputSchema)
        let outputViolations = TrailMCPSchemaConformance.violations(of: output, against: outputSchema)
        #expect(outputViolations.isEmpty, "\(outputViolations)")
    }
}

private func archiveFixture() -> LogArchiveExport {
    LogArchiveExport(
        path: "/tmp/archives/device-x.logarchive",
        bytes: 3_145_728,
        durationMilliseconds: 41_000,
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "mcp-export")
    )
}
