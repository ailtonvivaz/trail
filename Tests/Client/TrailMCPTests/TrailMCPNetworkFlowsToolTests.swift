import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("TrailMCP finite Network flows")
struct TrailMCPNetworkFlowsToolTests {
    @Test("list/detail/schema share one strict finite tool")
    func contractAndDispatch() async throws {
        let output = NetworkFlowQueryResult(
            deviceID: "device-a",
            trafficID: "traffic-a",
            operation: .detail,
            active: false,
            droppedEventCount: 2,
            flows: [NetworkFlowSummary(
                flowID: "flow-a",
                observedAt: "2026-08-03T12:00:00Z",
                method: "GET",
                url: "https://example.test/a",
                status: 200,
                eventKinds: [.request, .response]
            )],
            events: [],
            schemas: [],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-flow")
        )
        let fake = FakeTrailMCPClient(handlers: .init(
            queryNetworkFlows: { _, _, _, _, _, _ in output }
        ), deviceSessionID: "mcp-reader")
        let definition = try #require(NetworkFlowsTool.definitions(
            client: fake,
            environmentDeviceID: "device-a"
        ).first)

        #expect(definition.tool.name == "list_network_flows")
        #expect(definition.tool.annotations.readOnlyHint == true)
        let result = try await definition.handler([
            "operation": "detail",
            "trafficId": "traffic-a",
            "flowId": "flow-a",
        ])

        #expect(result.isError == false)
        let expected = try Value(output)
        #expect(result.structuredContent == expected)
        #expect(await fake.invocations == [.queryNetworkFlows(
            deviceID: "@session:mcp-reader:device-a",
            trafficID: "traffic-a",
            operation: .detail,
            flowID: "flow-a",
            limit: 20,
            filter: .none
        )])
    }

    @Test("list, detail, and schema outputs conform to the closed output schema")
    func outputConformsToSchema() async throws {
        let reference = try NetworkBodyReference(
            sha256: String(repeating: "a", count: 64),
            byteCount: 20,
            capturedCount: 10,
            mediaType: "application/json",
            charset: "utf-8",
            contentEncoding: "gzip",
            filename: "body.json",
            truncated: true
        )
        let event = NetworkFlowEventDetail(
            kind: .error,
            observedAt: "2026-08-03T12:00:01Z",
            monotonicNanoseconds: 1_234,
            method: "POST",
            url: "https://example.test/a",
            status: 503,
            statusText: "Service Unavailable",
            body: try NetworkBodySummary(
                byteCount: 20,
                capturedByteCount: 10,
                truncated: true,
                contentType: "application/json",
                reference: reference
            ),
            timing: try NetworkTiming(
                totalMilliseconds: 42.5,
                phases: [
                    try NetworkTimingPhase(
                        kind: .wait, startMilliseconds: 1, durationMilliseconds: 40)
                ]
            ),
            failureStage: .response,
            failureKind: .timeout,
            errorCode: "timeout",
            errorMessage: "The request timed out."
        )
        let output = NetworkFlowQueryResult(
            deviceID: "device-a",
            trafficID: "traffic-a",
            operation: .detail,
            active: true,
            droppedEventCount: 2,
            flows: [
                NetworkFlowSummary(
                    flowID: "flow-a",
                    observedAt: "2026-08-03T12:00:00Z",
                    method: "POST",
                    url: "https://example.test/a",
                    status: 503,
                    eventKinds: [.request, .response, .timing, .error]
                )
            ],
            events: [event],
            schemas: [
                NetworkBodySchemaSummary(direction: .response, contentType: "application/json")
            ],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-flow")
        )
        let fake = FakeTrailMCPClient(
            handlers: .init(queryNetworkFlows: { _, _, _, _, _, _ in output })
        )
        let definition = try #require(
            NetworkFlowsTool.definitions(client: fake, environmentDeviceID: "device-a").first
        )
        let schema = try #require(definition.tool.outputSchema)

        for arguments: [String: Value] in [
            ["operation": "list", "trafficId": "traffic-a"],
            ["operation": "detail", "trafficId": "traffic-a", "flowId": "flow-a"],
            ["operation": "schema", "trafficId": "traffic-a", "flowId": "flow-a"],
        ] {
            let structured = try #require(try await definition.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: structured, against: schema) == [])
        }
    }

    @Test("operation shape and list limit fail before dispatch")
    func validation() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try #require(NetworkFlowsTool.definitions(
            client: fake,
            environmentDeviceID: "device-a"
        ).first)

        await #expect(throws: TrailMCPArgumentError.self) {
            try await definition.handler([
                "operation": "detail",
                "trafficId": "traffic-a",
            ])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            try await definition.handler([
                "operation": "list",
                "trafficId": "traffic-a",
                "limit": 101,
            ])
        }
        #expect(await fake.invocations.isEmpty)
    }
}
