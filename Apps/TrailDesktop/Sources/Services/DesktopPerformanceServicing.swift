import Foundation
import OSLog
import TrailClient

protocol DesktopPerformanceServicing: Sendable {
    func performanceCapability(deviceID: String) async throws -> DesktopPerformanceCapability
    func samplePerformance(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPerformanceSample
    /// The app's samples as the daemon takes them (`performance` observation topic): a failed
    /// reading is a `.failure` element, not the end; the client below reconnects on its own.
    func observePerformance(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPerformanceSample, any Error>>, any Error>
}

extension DesktopPerformanceServicing {
    /// Finite fallback for services without the observation channel: one sample, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observePerformance(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPerformanceSample, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    let sample = try await service.samplePerformance(
                        deviceID: deviceID,
                        applicationID: applicationID
                    )
                    continuation.yield(.value(.success(sample)))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite performance read cancelled")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite performance read failed code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension TrailObservedReading {
    /// A reading as the Desktop tool controllers consume it: the mapped value, or why there is
    /// none (the daemon's error, or a payload the Desktop rejects). Either way the observation
    /// goes on.
    func desktopToolResult<Mapped>(
        _ map: (Value) throws -> Mapped
    ) -> Result<Mapped, any Error> {
        switch self {
        case let .available(value):
            Result { try map(value) }
        case let .unavailable(error):
            .failure(error)
        }
    }
}

enum DesktopPerformanceServiceError: Error, Hashable, Sendable {
    case responseDeviceMismatch
    case responseApplicationMismatch
    case invalidCPU
    case invalidProcessID
    case invalidMemory
    case invalidMetric(String)

    var technicalCode: String {
        switch self {
        case .responseDeviceMismatch: "performance_response_device_mismatch"
        case .responseApplicationMismatch: "performance_response_application_mismatch"
        case .invalidCPU: "performance_response_invalid_cpu"
        case .invalidProcessID: "performance_response_invalid_process_id"
        case .invalidMemory: "performance_response_invalid_memory"
        case let .invalidMetric(field): "performance_response_invalid_\(field)"
        }
    }
}

extension TrailDesktopService: DesktopPerformanceServicing {
    func performanceCapability(deviceID: String) async throws -> DesktopPerformanceCapability {
        let report = try await client.toolCapabilities(deviceID: deviceID)
        guard report.deviceID == deviceID else {
            throw DesktopPerformanceServiceError.responseDeviceMismatch
        }
        return Self.mapPerformanceCapability(report)
    }

    func samplePerformance(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPerformanceSample {
        let sample = try await client.samplePerformance(
            deviceID: deviceID,
            applicationID: applicationID
        )
        try Task.checkCancellation()
        return try Self.mapPerformanceSample(
            sample,
            expectedDeviceID: deviceID,
            expectedApplicationID: applicationID
        )
    }

    func observePerformance(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPerformanceSample, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<PerformanceSample>>.performance(
                deviceID: deviceID,
                applicationID: applicationID
            )),
            topic: "performance"
        ) { reading in
            reading.desktopToolResult {
                try Self.mapPerformanceSample(
                    $0,
                    expectedDeviceID: deviceID,
                    expectedApplicationID: applicationID
                )
            }
        }
    }

    static func mapPerformanceCapability(
        _ report: ToolCapabilityReport
    ) -> DesktopPerformanceCapability {
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .performance }) else {
            return DesktopPerformanceCapability(sample: DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "performance_capability_missing",
                    message: "The selected provider did not report Performance."
                )
            ))
        }

        guard let operation = capability.operations.first(where: { $0.operationID == "sample" }) else {
            return DesktopPerformanceCapability(sample: DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "performance_sample_missing",
                    message: "The selected provider did not report the Performance sample operation."
                )
            ))
        }

        let status: DesktopToolOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        let diagnostic = operation.diagnostic ?? capability.diagnostic
        return DesktopPerformanceCapability(sample: DesktopToolOperationAvailability(
            status: status,
            diagnostic: diagnostic.map {
                DesktopToolDiagnostic(code: $0.code, message: $0.message)
            }
        ))
    }

    static func mapPerformanceSample(
        _ sample: PerformanceSample,
        expectedDeviceID: String,
        expectedApplicationID: String
    ) throws -> DesktopPerformanceSample {
        guard sample.deviceID == expectedDeviceID else {
            throw DesktopPerformanceServiceError.responseDeviceMismatch
        }
        guard sample.applicationID == expectedApplicationID else {
            throw DesktopPerformanceServiceError.responseApplicationMismatch
        }
        guard sample.selectedProcessID.map({ $0 > 0 }) ?? true else {
            throw DesktopPerformanceServiceError.invalidProcessID
        }
        guard sample.metrics.cpuPercent.map({ $0.isFinite && $0 >= 0 }) ?? true else {
            throw DesktopPerformanceServiceError.invalidCPU
        }
        guard sample.metrics.residentMemoryBytes.map({
            $0 > 0 && $0 <= UInt64(Int64.max)
        }) ?? true else {
            throw DesktopPerformanceServiceError.invalidMemory
        }
        try validatePerformanceDetails(sample.metrics)

        let targetSource: DesktopPerformanceTargetSource = switch sample.targetSource {
        case .explicitProcess: .explicitProcess
        case .application: .application
        case .foreground: .foreground
        case .unresolved: .unresolved
        }
        return DesktopPerformanceSample(
            deviceID: sample.deviceID,
            sessionID: sample.sessionID,
            generation: sample.generation,
            capturedAt: sample.capturedAt,
            applicationID: expectedApplicationID,
            selectedProcessID: sample.selectedProcessID,
            targetSource: targetSource,
            cpuPercent: sample.metrics.cpuPercent,
            residentMemoryBytes: sample.metrics.residentMemoryBytes,
            details: DesktopPerformanceDetails(
                memory: sample.metrics.memory.map {
                    DesktopPerformanceMemoryMetrics(
                        physicalFootprintBytes: $0.physicalFootprintBytes,
                        peakPhysicalFootprintBytes: $0.peakPhysicalFootprintBytes,
                        virtualMemoryBytes: $0.virtualMemoryBytes,
                        wiredMemoryBytes: $0.wiredMemoryBytes,
                        totalPSSBytes: $0.totalPSSBytes,
                        javaHeapBytes: $0.javaHeapBytes,
                        nativeHeapBytes: $0.nativeHeapBytes,
                        graphicsBytes: $0.graphicsBytes,
                        codeBytes: $0.codeBytes,
                        stackBytes: $0.stackBytes,
                        systemBytes: $0.systemBytes
                    )
                },
                process: sample.metrics.process.map {
                    DesktopPerformanceProcessMetrics(
                        threadCount: $0.threadCount,
                        runningThreadCount: $0.runningThreadCount,
                        fileDescriptorCount: $0.fileDescriptorCount
                    )
                },
                diskIO: sample.metrics.diskIO.map {
                    DesktopPerformanceDiskIOMetrics(
                        readBytes: $0.readBytes,
                        writtenBytes: $0.writtenBytes,
                        readBytesPerSecond: $0.readBytesPerSecond,
                        writtenBytesPerSecond: $0.writtenBytesPerSecond
                    )
                },
                network: sample.metrics.network.map {
                    DesktopPerformanceNetworkMetrics(
                        receivedBytesPerSecond: $0.receivedBytesPerSecond,
                        sentBytesPerSecond: $0.sentBytesPerSecond,
                        openSocketCount: $0.openSocketCount,
                        establishedConnectionCount: $0.establishedConnectionCount
                    )
                },
                frames: sample.metrics.frames.map {
                    DesktopPerformanceFrameMetrics(
                        jankPercent: $0.jankPercent,
                        droppedFrameCount: $0.droppedFrameCount,
                        totalFrameCount: $0.totalFrameCount,
                        p50Milliseconds: $0.p50Milliseconds,
                        p90Milliseconds: $0.p90Milliseconds,
                        p95Milliseconds: $0.p95Milliseconds,
                        p99Milliseconds: $0.p99Milliseconds,
                        frameDeadlineMilliseconds: $0.frameDeadlineMilliseconds,
                        refreshRateHz: $0.refreshRateHz
                    )
                },
                hang: sample.metrics.hang.map {
                    DesktopPerformanceHangMetrics(
                        state: performanceHangState($0.state),
                        observedStallMilliseconds: $0.observedStallMilliseconds,
                        reasonCode: $0.reasonCode
                    )
                },
                diagnostics: sample.diagnostics.map {
                    DesktopPerformanceDiagnostic(code: $0.code, message: $0.message)
                }
            ),
            diagnosticNote: sample.note.map { DesktopPerformanceNote(code: sample.noteCode, message: $0) },
            correlationID: sample.metadata.correlationID
        )
    }

    private static func performanceHangState(
        _ state: PerformanceHangState
    ) -> DesktopPerformanceHangState {
        switch state {
        case .responsive: .responsive
        case .stale: .stale
        case .hung: .hung
        }
    }

    private static func validatePerformanceDetails(_ metrics: PerformanceMetrics) throws {
        if let memory = metrics.memory {
            let byteValues: [(String, UInt64?)] = [
                ("physical_footprint", memory.physicalFootprintBytes),
                ("peak_physical_footprint", memory.peakPhysicalFootprintBytes),
                ("virtual_memory", memory.virtualMemoryBytes),
                ("wired_memory", memory.wiredMemoryBytes),
                ("total_pss", memory.totalPSSBytes),
                ("java_heap", memory.javaHeapBytes),
                ("native_heap", memory.nativeHeapBytes),
                ("graphics", memory.graphicsBytes),
                ("code", memory.codeBytes),
                ("stack", memory.stackBytes),
                ("system", memory.systemBytes),
            ]
            for (field, value) in byteValues {
                guard value.map({ $0 <= UInt64(Int64.max) }) ?? true else {
                    throw DesktopPerformanceServiceError.invalidMetric(field)
                }
            }
        }

        if let process = metrics.process {
            try validateNonnegative([
                ("thread_count", process.threadCount),
                ("running_thread_count", process.runningThreadCount),
                ("file_descriptor_count", process.fileDescriptorCount),
            ])
            if let running = process.runningThreadCount,
               let total = process.threadCount,
               running > total
            {
                throw DesktopPerformanceServiceError.invalidMetric("running_thread_count")
            }
        }

        if let disk = metrics.diskIO {
            for (field, value) in [
                ("disk_read_bytes", disk.readBytes),
                ("disk_written_bytes", disk.writtenBytes),
            ] {
                guard value.map({ $0 <= UInt64(Int64.max) }) ?? true else {
                    throw DesktopPerformanceServiceError.invalidMetric(field)
                }
            }
            try validateFiniteNonnegative([
                ("disk_read_rate", disk.readBytesPerSecond),
                ("disk_write_rate", disk.writtenBytesPerSecond),
            ])
        }

        if let network = metrics.network {
            try validateFiniteNonnegative([
                ("network_receive_rate", network.receivedBytesPerSecond),
                ("network_send_rate", network.sentBytesPerSecond),
            ])
            try validateNonnegative([
                ("open_socket_count", network.openSocketCount),
                ("established_connection_count", network.establishedConnectionCount),
            ])
        }

        if let frames = metrics.frames {
            try validateFiniteNonnegative([
                ("frame_p50", frames.p50Milliseconds),
                ("frame_p90", frames.p90Milliseconds),
                ("frame_p95", frames.p95Milliseconds),
                ("frame_p99", frames.p99Milliseconds),
                ("frame_deadline", frames.frameDeadlineMilliseconds),
                ("refresh_rate", frames.refreshRateHz),
            ])
            try validateNonnegative([
                ("dropped_frame_count", frames.droppedFrameCount),
                ("total_frame_count", frames.totalFrameCount),
            ])
            guard frames.jankPercent.map({ $0.isFinite && (0 ... 100).contains($0) }) ?? true else {
                throw DesktopPerformanceServiceError.invalidMetric("jank_percent")
            }
            if let dropped = frames.droppedFrameCount,
               let total = frames.totalFrameCount,
               dropped > total
            {
                throw DesktopPerformanceServiceError.invalidMetric("dropped_frame_count")
            }
        }

        if let hang = metrics.hang {
            try validateFiniteNonnegative([
                ("hang_stall", hang.observedStallMilliseconds),
            ])
        }
    }

    private static func validateNonnegative(_ values: [(String, Int?)]) throws {
        for (field, value) in values where value.map({ $0 < 0 }) == true {
            throw DesktopPerformanceServiceError.invalidMetric(field)
        }
    }

    private static func validateFiniteNonnegative(_ values: [(String, Double?)]) throws {
        for (field, value) in values {
            guard value.map({ $0.isFinite && $0 >= 0 }) ?? true else {
                throw DesktopPerformanceServiceError.invalidMetric(field)
            }
        }
    }
}
