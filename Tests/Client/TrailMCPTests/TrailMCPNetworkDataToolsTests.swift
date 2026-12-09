import CryptoKit
import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP network condition and export tools")
struct TrailMCPNetworkDataToolsTests {
    @Test("condition operations dispatch once; presets reject custom values")
    func conditionDispatch() async throws {
        let client = makeNetworkDataClient()
        let tool = try definition("set_network_condition", client: client)
        let schema = try #require(tool.tool.outputSchema)

        for arguments: [String: Value] in [
            ["operation": "status", "trafficId": "traffic-one"],
            ["operation": "apply", "trafficId": "traffic-one", "profile": "3g"],
            [
                "operation": "apply", "trafficId": "traffic-one", "profile": "custom",
                "downKbps": 500, "latencyMs": 300, "loss": 0.1,
            ],
            ["operation": "clear", "trafficId": "traffic-one"],
            ["operation": "reconcile", "trafficId": "traffic-one"],
        ] {
            #expect(
                TrailMCPSchemaConformance.violations(
                    of: .object(arguments),
                    against: tool.tool.inputSchema
                ) == []
            )
            let output = try #require(try await tool.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler([
                "operation": "apply", "trafficId": "traffic-one", "profile": "3g", "downKbps": 1,
            ])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["operation": "status", "trafficId": "c", "profile": "3g"])
        }

        #expect(
            await client.invocations == [
                .networkConditionState(trafficID: "traffic-one"),
                .applyNetworkCondition(trafficID: "traffic-one", condition: try .preset(.threeG)),
                .applyNetworkCondition(
                    trafficID: "traffic-one",
                    condition: try NetworkCondition(
                        profile: .custom,
                        downKbps: 500,
                        upKbps: 0,
                        latencyMilliseconds: 300,
                        loss: 0.1
                    )
                ),
                .clearNetworkCondition(trafficID: "traffic-one"),
                .reconcileNetworkCondition(trafficID: "traffic-one"),
            ])
    }

    @Test("a text body comes back inline, and the default direction is the response")
    func inlineTextBody() async throws {
        let client = makeNetworkDataClient()
        let tool = try definition("export_network_flows", client: client)
        let arguments: [String: Value] = [
            "operation": "body", "trafficId": "traffic-one", "flowId": "flow-1",
        ]

        let result = try await tool.handler(arguments)
        let output = try #require(result.structuredContent)

        #expect(output.objectValue?["text"] == #"{"ok":true}"#)
        #expect(output.objectValue?["base64"] == nil)
        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
        #expect(
            await client.invocations == [
                .readNetworkFlowBody(trafficID: "traffic-one", flowID: "flow-1", direction: .response)
            ])
    }

    @Test("body and HAR are written to an absolute path, never over a file without overwrite")
    func writesFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-mcp-network-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = try definition("export_network_flows", client: makeNetworkDataClient())
        let bodyPath = directory.appendingPathComponent("body.json").path
        let harPath = directory.appendingPathComponent("traffic.har").path

        let body = try await tool.handler([
            "operation": "body", "trafficId": "traffic-one", "flowId": "flow-1",
            "direction": "request", "path": .string(bodyPath),
        ])
        let har = try await tool.handler([
            "operation": "har", "trafficId": "traffic-one", "path": .string(harPath),
        ])

        #expect(body.structuredContent?.objectValue?["path"] == .string(bodyPath))
        #expect(try Data(contentsOf: URL(fileURLWithPath: bodyPath)) == bodyData)
        #expect(har.structuredContent?.objectValue?["byteCount"] == .int(harData.count))
        #expect(try Data(contentsOf: URL(fileURLWithPath: harPath)) == harData)
        await #expect(throws: (any Error).self) {
            _ = try await tool.handler([
                "operation": "har", "trafficId": "traffic-one", "path": .string(harPath),
            ])
        }
        _ = try await tool.handler([
            "operation": "har", "trafficId": "traffic-one", "path": .string(harPath),
            "overwrite": true,
        ])
    }

    @Test("export rejects a relative path and a HAR without a path before dispatch")
    func rejectsRelativePaths() async throws {
        let client = makeNetworkDataClient()
        let tool = try definition("export_network_flows", client: client)

        for arguments: [String: Value] in [
            ["operation": "har", "trafficId": "traffic-one"],
            ["operation": "har", "trafficId": "traffic-one", "path": "traffic.har"],
            ["operation": "body", "trafficId": "traffic-one"],
            ["operation": "body", "trafficId": "traffic-one", "flowId": "f", "direction": "both"],
        ] {
            await #expect(throws: (any Error).self) {
                _ = try await tool.handler(arguments)
            }
        }
        #expect(await client.invocations.isEmpty)
    }
}

private let bodyData = Data(#"{"ok":true}"#.utf8)
private let harData = Data(#"{"log":{"version":"1.2","entries":[]}}"#.utf8)

private func definition(
    _ name: String,
    client: FakeTrailMCPClient
) throws -> TrailMCPToolDefinition {
    try #require(NetworkDataTools.definitions(client: client).filter { $0.tool.name.hasSuffix(name.drop(while: { $0 != "_" })) }.routed)
}

private func makeNetworkDataClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.networkCondition = { trafficID in
        try NetworkConditionState(
            trafficID: trafficID,
            condition: .preset(.threeG),
            generation: 2,
            metadata: .init(protocolVersion: .current, correlationID: "condition")
        )
    }
    handlers.readNetworkFlowBody = { trafficID, _, _ in
        let digest = SHA256.hash(data: bodyData).map { String(format: "%02x", $0) }.joined()
        return try NetworkBodyReadResult(
            trafficID: trafficID,
            reference: NetworkBodyReference(
                sha256: digest,
                byteCount: bodyData.count,
                capturedCount: bodyData.count,
                mediaType: "application/json",
                truncated: false
            ),
            data: bodyData,
            protocolVersion: .current
        )
    }
    handlers.exportNetworkHAR = { trafficID in
        try NetworkHARExportResult(trafficID: trafficID, data: harData, protocolVersion: .current)
    }
    return FakeTrailMCPClient(handlers: handlers)
}
