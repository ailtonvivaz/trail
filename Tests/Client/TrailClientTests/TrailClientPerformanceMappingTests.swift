import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient performance mapping")
struct TrailClientPerformanceMappingTests {
    @Test("A performance sample preserves every metric and the ordered diagnostics with their fields")
    func detailedSample() throws {
        let capturedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let response = Components.Schemas.PerformanceSampleResponse(
            deviceId: "ios-simulator:fixture",
            sessionId: "session-performance",
            generation: 3,
            capturedAt: capturedAt,
            applicationId: "com.example.app",
            selectedProcessId: 42,
            targetSource: .application,
            metrics: .init(
                cpuPercent: 12.5,
                residentMemoryBytes: 8_388_608,
                memory: .init(
                    physicalFootprintBytes: 7_340_032, peakPhysicalFootprintBytes: 9_437_184,
                    virtualMemoryBytes: 4_294_967_296, wiredMemoryBytes: 0, totalPSSBytes: 6_291_456,
                    javaHeapBytes: 1_024, nativeHeapBytes: 2_048, graphicsBytes: 3_072,
                    codeBytes: 4_096, stackBytes: 5_120, systemBytes: 6_144
                ),
                process: .init(threadCount: 8, runningThreadCount: 0, fileDescriptorCount: 0),
                diskIo: .init(
                    readBytes: 65_536, writtenBytes: 32_768,
                    readBytesPerSecond: 850.5, writtenBytesPerSecond: 125.25
                ),
                network: .init(
                    receivedBytesPerSecond: 41.5, sentBytesPerSecond: 37.25,
                    openSocketCount: 7, establishedConnectionCount: 2
                ),
                frames: .init(
                    jankPercent: 2.5, droppedFrameCount: 5, totalFrameCount: 200,
                    p50Milliseconds: 4, p90Milliseconds: 6, p95Milliseconds: 9, p99Milliseconds: 26,
                    frameDeadlineMilliseconds: 16.67, refreshRateHz: 60
                ),
                hang: .init(state: .stale, observedStallMilliseconds: 250.5, reasonCode: "sample_delayed")
            ),
            note: "Some metrics are estimates.",
            noteCode: .metricsPartial,
            diagnostics: [
                .init(code: "estimate", message: "Estimated rate.", fields: [.init(key: "metric", value: "diskIo")]),
                .init(code: "device_scope", message: "Frames cover the entire device."),
            ],
            metadata: .init(protocolVersion: .init(major: 0, minor: 6), correlationId: "corr-performance")
        )

        let sample = try GeneratedModelMapper.performanceSample(response)

        let expected = PerformanceSample(
            deviceID: "ios-simulator:fixture",
            sessionID: "session-performance",
            generation: 3,
            capturedAt: capturedAt,
            applicationID: "com.example.app",
            selectedProcessID: 42,
            targetSource: .application,
            metrics: .init(
                cpuPercent: 12.5,
                residentMemoryBytes: 8_388_608,
                memory: .init(
                    physicalFootprintBytes: 7_340_032, peakPhysicalFootprintBytes: 9_437_184,
                    virtualMemoryBytes: 4_294_967_296, wiredMemoryBytes: 0, totalPSSBytes: 6_291_456,
                    javaHeapBytes: 1_024, nativeHeapBytes: 2_048, graphicsBytes: 3_072,
                    codeBytes: 4_096, stackBytes: 5_120, systemBytes: 6_144
                ),
                process: .init(threadCount: 8, runningThreadCount: 0, fileDescriptorCount: 0),
                diskIO: .init(
                    readBytes: 65_536, writtenBytes: 32_768,
                    readBytesPerSecond: 850.5, writtenBytesPerSecond: 125.25
                ),
                network: .init(
                    receivedBytesPerSecond: 41.5, sentBytesPerSecond: 37.25,
                    openSocketCount: 7, establishedConnectionCount: 2
                ),
                frames: .init(
                    jankPercent: 2.5, droppedFrameCount: 5, totalFrameCount: 200,
                    p50Milliseconds: 4, p90Milliseconds: 6, p95Milliseconds: 9, p99Milliseconds: 26,
                    frameDeadlineMilliseconds: 16.67, refreshRateHz: 60
                ),
                hang: .init(state: .stale, observedStallMilliseconds: 250.5, reasonCode: "sample_delayed")
            ),
            note: "Some metrics are estimates.",
            noteCode: "metrics_partial",
            diagnostics: [
                .init(code: "estimate", message: "Estimated rate.", fields: [.init(key: "metric", value: "diskIo")]),
                .init(code: "device_scope", message: "Frames cover the entire device."),
            ],
            metadata: .init(protocolVersion: .init(major: 0, minor: 6), correlationID: "corr-performance")
        )
        #expect(sample == expected)
    }

    @Test("Invalid measurements are rejected before the sample reaches the gauges")
    func invalidMeasurements() {
        let invalid: [Components.Schemas.PerformanceMetrics] = [
            .init(memory: .init(virtualMemoryBytes: -1)),
            .init(memory: .init(physicalFootprintBytes: 5, peakPhysicalFootprintBytes: 4)),
            .init(process: .init(threadCount: 2, runningThreadCount: 3)),
            .init(diskIo: .init(readBytesPerSecond: .infinity)),
            .init(network: .init(openSocketCount: 1, establishedConnectionCount: 2)),
            .init(frames: .init(p50Milliseconds: 10, p99Milliseconds: 8)),
            .init(hang: .init(state: .stale, observedStallMilliseconds: -1)),
        ]
        for metrics in invalid {
            #expect(throws: TrailClientError.self) {
                try GeneratedModelMapper.performanceSample(.init(
                    deviceId: "ios-simulator:fixture", sessionId: "session-performance", generation: 1,
                    capturedAt: Date(timeIntervalSince1970: 1_800_000_000), targetSource: .foreground,
                    metrics: metrics,
                    metadata: .init(protocolVersion: .init(major: 0, minor: 6), correlationId: "corr-invalid")
                ))
            }
        }
    }

    @Test("Missing metrics stay absent while an observed zero is preserved")
    func sparseSample() throws {
        let capturedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = try GeneratedModelMapper.performanceSample(.init(
            deviceId: "android-emulator:fixture", sessionId: "session-performance", generation: 1,
            capturedAt: capturedAt, targetSource: .foreground,
            metrics: .init(memory: .init(graphicsBytes: 0)),
            metadata: .init(protocolVersion: .init(major: 0, minor: 6), correlationId: "corr-sparse")
        ))
        #expect(sample == PerformanceSample(
            deviceID: "android-emulator:fixture", sessionID: "session-performance", generation: 1,
            capturedAt: capturedAt, applicationID: nil, selectedProcessID: nil, targetSource: .foreground,
            metrics: .init(memory: .init(graphicsBytes: 0)), note: nil,
            metadata: .init(protocolVersion: .init(major: 0, minor: 6), correlationID: "corr-sparse")
        ))
    }
}
