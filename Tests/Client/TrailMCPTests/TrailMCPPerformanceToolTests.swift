import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP performance tool")
struct TrailMCPPerformanceToolTests {
    @Test("schema matches the Codable performance sample")
    func schemaContract() throws {
        let definition = try #require(
            PerformanceTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil)
                .first
        )

        #expect(definition.tool.name == "sample_performance")
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == true)
        #expect(definition.tool.annotations.openWorldHint == false)

        let input = try schemaObject(definition.tool.inputSchema)
        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(input["additionalProperties"] == false)
        #expect(input["required"] == nil)
        #expect(
            try #require(input["properties"]?.objectValue).keys.sorted() == [
                "applicationId",
                "deviceId",
                "processId",
            ]
        )

        let output = try schemaObject(try #require(definition.tool.outputSchema))
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(output["additionalProperties"] == false)
        let properties = try #require(output["properties"]?.objectValue)
        #expect(try schemaObject(try #require(properties["capturedAt"]))["type"] == "number")
        let metrics = try schemaObject(try #require(properties["metrics"]))
        #expect(metrics["additionalProperties"] == false)
        #expect(metrics["required"] == nil)
        #expect(
            try #require(metrics["properties"]?.objectValue).keys.sorted() == [
                "cpuPercent",
                "diskIo",
                "frames",
                "hang",
                "memory",
                "network",
                "process",
                "residentMemoryBytes",
            ]
        )
    }

    @Test("default and explicit targets dispatch exactly once each")
    func exactDispatch() async throws {
        let expected = performanceFixture()
        let fake = FakeTrailMCPClient(
            handlers: .init(samplePerformance: { _, _, _ in expected })
        )
        let definition = try #require(
            PerformanceTool.definitions(client: fake, environmentDeviceID: "ios:environment")
                .first
        )

        let defaultResult = try await definition.handler([:])
        let explicitResult = try await definition.handler([
            "deviceId": "ios:explicit",
            "applicationId": "dev.trail.Sample",
            "processId": 4242,
        ])
        let expectedValue = try Value(expected)

        #expect(defaultResult.structuredContent == expectedValue)
        #expect(explicitResult.structuredContent == expectedValue)
        #expect(
            await fake.invocations == [
                .samplePerformance(
                    deviceID: "ios:environment",
                    applicationID: nil,
                    processID: nil
                ),
                .samplePerformance(
                    deviceID: "ios:explicit",
                    applicationID: "dev.trail.Sample",
                    processID: 4242
                ),
            ]
        )
    }

    @Test("output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(samplePerformance: { _, _, _ in performanceFixture() })
        )
        let definition = try #require(
            PerformanceTool.definitions(client: fake, environmentDeviceID: "ios:environment")
                .first
        )

        let output = try #require(try await definition.handler([:]).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("unknown fields and invalid types fail before dispatch")
    func strictArguments() async throws {
        let fake = FakeTrailMCPClient()
        let definition = try #require(
            PerformanceTool.definitions(client: fake, environmentDeviceID: nil).first
        )

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(["processId": "4242"])
        }
        await #expect(
            throws: TrailMCPArgumentError(message: "Unknown argument: sampleWindow."),
            performing: {
                _ = try await definition.handler(["sampleWindow": 5])
            }
        )
        #expect(await fake.invocations.isEmpty)
    }

    private func schemaObject(_ value: Value) throws -> [String: Value] {
        try #require(value.objectValue)
    }
}

private func performanceFixture() -> PerformanceSample {
    PerformanceSample(
        deviceID: "ios:canonical",
        sessionID: "session-performance",
        generation: 4,
        capturedAt: Date(timeIntervalSinceReferenceDate: 123),
        applicationID: "dev.trail.Sample",
        selectedProcessID: 4242,
        targetSource: .explicitProcess,
        metrics: PerformanceMetrics(
            cpuPercent: 12.5,
            residentMemoryBytes: 1_048_576,
            memory: PerformanceMemoryMetrics(
                physicalFootprintBytes: 1, peakPhysicalFootprintBytes: 2,
                virtualMemoryBytes: 3, wiredMemoryBytes: 4, totalPSSBytes: 5,
                javaHeapBytes: 6, nativeHeapBytes: 7, graphicsBytes: 8, codeBytes: 9,
                stackBytes: 10, systemBytes: 11),
            process: PerformanceProcessMetrics(
                threadCount: 12, runningThreadCount: 3, fileDescriptorCount: 40),
            diskIO: PerformanceDiskIOMetrics(
                readBytes: 100, writtenBytes: 200, readBytesPerSecond: 1.5,
                writtenBytesPerSecond: 2.5),
            network: PerformanceNetworkMetrics(
                receivedBytesPerSecond: 10.5, sentBytesPerSecond: 4.5, openSocketCount: 3,
                establishedConnectionCount: 2),
            frames: PerformanceFrameMetrics(
                jankPercent: 1.5, droppedFrameCount: 2, totalFrameCount: 600,
                p50Milliseconds: 8.3, p90Milliseconds: 12, p95Milliseconds: 14,
                p99Milliseconds: 20, frameDeadlineMilliseconds: 16.7, refreshRateHz: 60),
            hang: PerformanceHangMetrics(
                state: .stale, observedStallMilliseconds: 250, reasonCode: "main_thread_busy")
        ),
        note: "One finite sample.",
        diagnostics: [
            SafeDiagnostic(
                code: "perf_sample", message: "Sample diagnostic.",
                fields: [.init(key: "scope", value: "application")])
        ],
        metadata: performanceMetadata
    )
}

private let performanceMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-performance"
)
