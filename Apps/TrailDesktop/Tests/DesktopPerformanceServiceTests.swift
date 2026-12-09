import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Performance service boundary")
struct DesktopPerformanceServiceTests {
    @Test("Capability mapping requires the sample operation to be ready")
    func mapsCapabilityStatusAndDiagnostics() {
        let ready = TrailDesktopService.mapPerformanceCapability(report(
            capabilityStatus: .ready,
            operationStatus: .ready
        ))
        #expect(ready.canSample)
        #expect(!ready.isDegraded)

        let degraded = TrailDesktopService.mapPerformanceCapability(report(
            capabilityStatus: .degraded,
            operationStatus: .degraded,
            diagnostic: SafeDiagnostic(code: "sampling_slow", message: "Sampling is degraded.")
        ))
        #expect(!degraded.canSample)
        #expect(degraded.isDegraded)
        #expect(degraded.sample.diagnostic?.code == "sampling_slow")
    }

    @Test("A missing Performance capability remains typed and unavailable")
    func mapsMissingCapability() {
        let value = TrailDesktopService.mapPerformanceCapability(ToolCapabilityReport(
            providerID: "provider",
            deviceID: "device",
            sessionID: "session",
            generation: 1,
            capabilities: [],
            metadata: metadata
        ))

        #expect(!value.canSample)
        #expect(value.sample.status == .unavailable)
        #expect(value.sample.diagnostic?.code == "performance_capability_missing")
    }

    @Test("Sample mapping preserves optional observations and runtime identity")
    func mapsSample() throws {
        let capturedAt = Date(timeIntervalSince1970: 42)
        let value = try TrailDesktopService.mapPerformanceSample(
            PerformanceSample(
                deviceID: "device",
                sessionID: "session",
                generation: 7,
                capturedAt: capturedAt,
                applicationID: "app.example",
                selectedProcessID: 321,
                targetSource: .application,
                metrics: PerformanceMetrics(cpuPercent: 173.5, residentMemoryBytes: 4_096),
                note: "diagnostic only",
                noteCode: "application_not_running",
                metadata: metadata
            ),
            expectedDeviceID: "device",
            expectedApplicationID: "app.example"
        )

        #expect(value.deviceID == "device")
        #expect(value.sessionID == "session")
        #expect(value.generation == 7)
        #expect(value.capturedAt == capturedAt)
        #expect(value.applicationID == "app.example")
        #expect(value.selectedProcessID == 321)
        #expect(value.targetSource == .application)
        #expect(value.cpuPercent == 173.5)
        #expect(value.residentMemoryBytes == 4_096)
        #expect(value.diagnosticNote == DesktopPerformanceNote(code: "application_not_running", message: "diagnostic only"))
        #expect(value.correlationID == "correlation")
    }

    @Test("Sample mapping preserves rich metrics, diagnostics, and unavailable gaps")
    func mapsRichSample() throws {
        let value = try TrailDesktopService.mapPerformanceSample(
            PerformanceSample(
                deviceID: "device",
                sessionID: "session",
                generation: 7,
                capturedAt: .now,
                applicationID: "app.example",
                selectedProcessID: 321,
                targetSource: .application,
                metrics: PerformanceMetrics(
                    memory: PerformanceMemoryMetrics(
                        physicalFootprintBytes: 4_096,
                        totalPSSBytes: nil
                    ),
                    process: PerformanceProcessMetrics(
                        threadCount: 12,
                        runningThreadCount: 2,
                        fileDescriptorCount: 18
                    ),
                    diskIO: PerformanceDiskIOMetrics(
                        readBytes: 10_000,
                        writtenBytes: 20_000,
                        readBytesPerSecond: 1_000,
                        writtenBytesPerSecond: 2_000
                    ),
                    network: PerformanceNetworkMetrics(
                        receivedBytesPerSecond: nil,
                        sentBytesPerSecond: nil,
                        openSocketCount: nil,
                        establishedConnectionCount: nil
                    ),
                    frames: PerformanceFrameMetrics(
                        jankPercent: 4.5,
                        droppedFrameCount: 3,
                        totalFrameCount: 100,
                        p50Milliseconds: 8,
                        p90Milliseconds: 14,
                        p95Milliseconds: 18,
                        p99Milliseconds: 30,
                        frameDeadlineMilliseconds: 16.67,
                        refreshRateHz: 60
                    ),
                    hang: PerformanceHangMetrics(
                        state: .responsive,
                        observedStallMilliseconds: 0,
                        reasonCode: nil
                    )
                ),
                note: nil,
                diagnostics: [
                    SafeDiagnostic(
                        code: "network_metrics_unavailable",
                        message: "Network metrics are unavailable."
                    ),
                ],
                metadata: metadata
            ),
            expectedDeviceID: "device",
            expectedApplicationID: "app.example"
        )

        #expect(value.details.memory?.physicalFootprintBytes == 4_096)
        #expect(value.details.memory?.totalPSSBytes == nil)
        #expect(value.details.process?.runningThreadCount == 2)
        #expect(value.details.diskIO?.writtenBytesPerSecond == 2_000)
        #expect(value.details.network?.receivedBytesPerSecond == nil)
        #expect(value.details.frames?.jankPercent == 4.5)
        #expect(value.details.hang?.state == .responsive)
        #expect(value.details.diagnostics.map(\.code) == ["network_metrics_unavailable"])
        #expect(value.hasObservation)
    }

    @Test("Sample mapping rejects malformed rich metrics")
    func rejectsMalformedRichMetric() {
        #expect(throws: DesktopPerformanceServiceError.invalidMetric("jank_percent")) {
            try TrailDesktopService.mapPerformanceSample(
                PerformanceSample(
                    deviceID: "device",
                    sessionID: "session",
                    generation: 1,
                    capturedAt: .now,
                    applicationID: "app.example",
                    selectedProcessID: 1,
                    targetSource: .application,
                    metrics: PerformanceMetrics(frames: PerformanceFrameMetrics(
                        jankPercent: 101,
                        droppedFrameCount: 1,
                        totalFrameCount: 1,
                        p50Milliseconds: nil,
                        p90Milliseconds: nil,
                        p95Milliseconds: nil,
                        p99Milliseconds: nil,
                        frameDeadlineMilliseconds: nil,
                        refreshRateHz: nil
                    )),
                    note: nil,
                    metadata: metadata
                ),
                expectedDeviceID: "device",
                expectedApplicationID: "app.example"
            )
        }
    }

    @Test("Sample mapping rejects a response for another target")
    func rejectsMismatchedTarget() {
        #expect(throws: DesktopPerformanceServiceError.responseApplicationMismatch) {
            try TrailDesktopService.mapPerformanceSample(
                PerformanceSample(
                    deviceID: "device",
                    sessionID: "session",
                    generation: 1,
                    capturedAt: .now,
                    applicationID: "other.app",
                    selectedProcessID: 1,
                    targetSource: .application,
                    metrics: PerformanceMetrics(cpuPercent: 1, residentMemoryBytes: 1),
                    note: nil,
                    metadata: metadata
                ),
                expectedDeviceID: "device",
                expectedApplicationID: "app.example"
            )
        }
    }

    @Test("Sample mapping rejects memory that cannot be formatted safely")
    func rejectsOutOfRangeMemory() {
        #expect(throws: DesktopPerformanceServiceError.invalidMemory) {
            try TrailDesktopService.mapPerformanceSample(
                PerformanceSample(
                    deviceID: "device",
                    sessionID: "session",
                    generation: 1,
                    capturedAt: .now,
                    applicationID: "app.example",
                    selectedProcessID: 1,
                    targetSource: .application,
                    metrics: PerformanceMetrics(
                        cpuPercent: 1,
                        residentMemoryBytes: UInt64(Int64.max) + 1
                    ),
                    note: nil,
                    metadata: metadata
                ),
                expectedDeviceID: "device",
                expectedApplicationID: "app.example"
            )
        }
    }

    private func report(
        capabilityStatus: ToolCapabilityStatus,
        operationStatus: ToolCapabilityStatus,
        diagnostic: SafeDiagnostic? = nil
    ) -> ToolCapabilityReport {
        ToolCapabilityReport(
            providerID: "provider",
            deviceID: "device",
            sessionID: "session",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .performance,
                    status: capabilityStatus,
                    operations: [
                        ToolOperationAvailability(
                            operationID: "sample",
                            status: operationStatus,
                            diagnostic: diagnostic
                        ),
                    ]
                ),
            ],
            metadata: metadata
        )
    }

    private var metadata: ResponseMetadata {
        ResponseMetadata(protocolVersion: .current, correlationID: "correlation")
    }
}
