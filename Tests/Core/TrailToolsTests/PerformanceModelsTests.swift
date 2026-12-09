import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Trail Tools Performance models")
struct PerformanceModelsTests {
    @Test("Rich observations round-trip without synthesizing absent families")
    func richMetricsRoundTrip() throws {
        let metrics = try PerformanceMetrics(
            cpuPercent: 212.5,
            residentMemoryBytes: 512 * 1_024 * 1_024,
            memory: PerformanceMemoryMetrics(
                physicalFootprintBytes: 480 * 1_024 * 1_024,
                peakPhysicalFootprintBytes: 600 * 1_024 * 1_024,
                virtualMemoryBytes: 4 * 1_024 * 1_024 * 1_024,
                wiredMemoryBytes: 32 * 1_024 * 1_024
            ),
            process: PerformanceProcessMetrics(
                threadCount: 42,
                runningThreadCount: 3,
                fileDescriptorCount: 128
            ),
            diskIO: PerformanceDiskIOMetrics(
                readBytes: 1_000,
                writtenBytes: 2_000,
                readBytesPerSecond: 0,
                writtenBytesPerSecond: 123.5
            ),
            network: PerformanceNetworkMetrics(
                openSocketCount: 8,
                establishedConnectionCount: 3
            ),
            frames: PerformanceFrameMetrics(
                jankPercent: 0,
                droppedFrameCount: 0,
                totalFrameCount: 120,
                p50Milliseconds: 8,
                p90Milliseconds: 12,
                p95Milliseconds: 16,
                p99Milliseconds: 24
            )
        )
        let encoded = try JSONEncoder().encode(metrics)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        #expect(object["diskIo"] != nil)
        #expect(object["hang"] == nil)
        #expect(try JSONDecoder().decode(PerformanceMetrics.self, from: encoded) == metrics)
    }

    @Test("Observed zero rates and counts remain valid while empty nested metrics are rejected")
    func distinguishesObservedZeroFromAbsence() throws {
        let disk = try PerformanceDiskIOMetrics(
            readBytes: 0,
            writtenBytes: 0,
            readBytesPerSecond: 0,
            writtenBytesPerSecond: 0
        )
        let network = try PerformanceNetworkMetrics(
            receivedBytesPerSecond: 0,
            sentBytesPerSecond: 0,
            openSocketCount: 0,
            establishedConnectionCount: 0
        )

        #expect(disk.readBytesPerSecond == 0)
        #expect(network.openSocketCount == 0)
        #expect(try PerformanceProcessMetrics(
            threadCount: 4,
            runningThreadCount: 0,
            fileDescriptorCount: 0
        ).runningThreadCount == 0)
        #expect(throws: TrailError.self) { try PerformanceMemoryMetrics() }
        #expect(throws: TrailError.self) { try PerformanceProcessMetrics() }
        #expect(throws: TrailError.self) { try PerformanceDiskIOMetrics() }
        #expect(throws: TrailError.self) { try PerformanceNetworkMetrics() }
        #expect(throws: TrailError.self) { try PerformanceFrameMetrics() }
    }

    @Test("Frame and process invariants reject internally inconsistent observations")
    func rejectsInconsistentObservations() {
        #expect(throws: TrailError.self) {
            try PerformanceProcessMetrics(threadCount: 2, runningThreadCount: 3)
        }
        #expect(throws: TrailError.self) {
            try PerformanceFrameMetrics(
                droppedFrameCount: 11,
                totalFrameCount: 10
            )
        }
        #expect(throws: TrailError.self) {
            try PerformanceFrameMetrics(
                totalFrameCount: 10,
                p50Milliseconds: 20,
                p90Milliseconds: 10
            )
        }
    }
}
