import Foundation
import MCP
import Testing
import TrailClient
import TrailToolCalls
@testable import TrailMCP

@Suite("run_batch and assert_element")
struct TrailMCPBatchToolTests {
    private static let deviceID = "ios-simulator:batch"

    private static func tool(_ name: String, client: FakeTrailMCPClient, environment: [String: String] = [:]) throws
        -> TrailMCPToolDefinition
    {
        try #require(BatchTool.definitions(
            client: client,
            environmentDeviceID: deviceID,
            observations: TrailMCPObservationMemory(),
            environment: environment
        ).first { $0.tool.name == name })
    }

    private static let result = TrailActionBatchResult(
        batchID: "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a",
        deviceID: deviceID,
        verdict: .passed,
        startedAt: Date(timeIntervalSince1970: 1_800_000_000),
        steps: [
            .init(index: 0, tool: "fill", summary: "fill @e3", verdict: .passed),
            .init(index: 1, tool: "tap", summary: "tap \"Save\"", verdict: .passed),
        ]
    )

    @Test("Steps go through as written, with only the TRAIL_VAR_ values they name")
    func runsSteps() async throws {
        let sent = Locked<(String, [TrailActionBatchStep], [String: String])?>(nil)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.runActionBatch = { device, steps, secrets in
            sent.set((device, steps, secrets))
            return Self.result
        }
        let tool = try Self.tool("run_batch", client: FakeTrailMCPClient(handlers: handlers), environment: [
            "TRAIL_VAR_PASSWORD": "hunter2",
            "TRAIL_VAR_UNUSED": "x",
            "GITHUB_TOKEN": "never-read",
        ])

        let call = try await tool.handler(["steps": [
            ["fill": ["query": "@e3", "text": "${PASSWORD}"]],
            ["tap": ["query": "Save"], "timeout": "5s"],
        ]])

        let (device, steps, secrets) = try #require(sent.value)
        #expect(device == Self.deviceID)
        #expect(steps == [
            ["fill": .object(["query": .string("@e3"), "text": .string("${PASSWORD}")])],
            ["tap": .object(["query": .string("Save")]), "timeout": .string("5s")],
        ])
        #expect(secrets == ["PASSWORD": "hunter2"])
        #expect(call.isError == false)
        #expect(call.structuredContent?.objectValue?["verdict"] == "passed")
        #expect(call.structuredContent?.objectValue?["steps"]?.arrayValue?.count == 2)
    }

    @Test("get_batch without batchId reads the batch this server started last, even one whose call was cancelled")
    func readsLastBatch() async throws {
        let read = Locked<String?>(nil)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.runActionBatch = { _, _, _ in throw CancellationError() }
        handlers.readActionBatch = { id in
            read.set(id)
            return TrailActionBatchDetail(result: Self.result, steps: [])
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definitions = BatchTool.definitions(
            client: client,
            environmentDeviceID: Self.deviceID,
            observations: TrailMCPObservationMemory(),
            environment: [:]
        )
        let run = try #require(definitions.first { $0.tool.name == "run_batch" })
        let get = try #require(definitions.first { $0.tool.name == "get_batch" })

        await #expect(throws: CancellationError.self) {
            _ = try await run.handler(["steps": [["go_home": [:]]]])
        }
        _ = try await get.handler([:])

        #expect(read.value?.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/) != nil)
    }

    @Test("A name without a TRAIL_VAR_ value is refused before the daemon hears of the batch")
    func missingVariable() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.runActionBatch = { _, _, _ in
            Issue.record("The batch was sent")
            return Self.result
        }
        let tool = try Self.tool("run_batch", client: FakeTrailMCPClient(handlers: handlers), environment: [
            "PASSWORD": "hunter2",
        ])

        await #expect(throws: TrailClientError(
            code: .invalidArgument,
            message: "No value for ${PASSWORD}. Set TRAIL_VAR_PASSWORD in the environment.",
            details: [.init(key: "variable", value: "PASSWORD")]
        )) {
            _ = try await tool.handler(["steps": [["type_text": ["text": "${PASSWORD}"]]]])
        }
    }

    @Test("assert_element reads a text query as the CLI does and answers passed")
    func assertion() async throws {
        let condition = Locked<ElementWaitCondition?>(nil)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.assertElement = { _, received in
            condition.set(received)
            return TrailElementAssertion(
                passed: false,
                synchronization: TrailMCPConformanceFixtures.fullSynchronizationResult(deviceID: Self.deviceID)
            )
        }
        let tool = try Self.tool("assert_element", client: FakeTrailMCPClient(handlers: handlers))

        let call = try await tool.handler(["query": "@e7", "until": "appears"])

        #expect(condition.value == (try ElementWaitCondition(query: ElementQuery(elementID: "e7"), until: .appears)))
        #expect(call.structuredContent?.objectValue?["passed"] == false)
    }

    @Test("assert_element reads text that only starts like a reference as a value")
    func assertLabelLikeReference() async throws {
        let condition = Locked<ElementWaitCondition?>(nil)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.assertElement = { _, received in
            condition.set(received)
            return TrailElementAssertion(
                passed: true,
                synchronization: TrailMCPConformanceFixtures.fullSynchronizationResult(deviceID: Self.deviceID)
            )
        }
        let tool = try Self.tool("assert_element", client: FakeTrailMCPClient(handlers: handlers))

        _ = try await tool.handler(["query": "@elena", "until": "appears"])

        #expect(condition.value == (try ElementWaitCondition(query: ElementQuery(value: "@elena"), until: .appears)))
    }
}

/// A value a `@Sendable` fake handler writes and the test reads after the call.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
