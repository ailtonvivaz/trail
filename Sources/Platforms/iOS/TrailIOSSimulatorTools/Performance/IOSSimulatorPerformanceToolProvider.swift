import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: PerformanceToolProvider {
    public func samplePerformance(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()
        try requireIOSSimulator(context)

        let scope = PerformanceSamplingScope(context: context, request: request)
        return try await performanceSamplingCoordinator.sample(in: scope) {
            try await self.collectPerformanceSample(request, for: context)
        }
    }

    private func collectPerformanceSample(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()

        let target = try await resolvePerformanceTarget(request, context: context)
        try Task.checkCancellation()
        guard let processID = target.processID else {
            return PerformanceSample(
                context: context,
                capturedAt: Date(),
                applicationID: target.applicationID,
                selectedProcessID: nil,
                targetSource: .unresolved,
                metrics: try PerformanceMetrics(),
                note: target.note ?? .noForegroundProcess,
                diagnostics: [
                    SafeDiagnostic(
                        code: "ios_performance_target_unresolved",
                        message: "No iOS Simulator process was available for performance sampling."
                    ),
                ]
            )
        }

        guard let measurement = try await processSampler.sample(processID: processID) else {
            try Task.checkCancellation()
            return PerformanceSample(
                context: context,
                capturedAt: Date(),
                applicationID: target.applicationID,
                selectedProcessID: processID,
                targetSource: target.source,
                metrics: try PerformanceMetrics(),
                note: .processUnavailable,
                diagnostics: [
                    SafeDiagnostic(
                        code: "ios_performance_process_unavailable",
                        message: "The resolved process ended or libproc could not observe it."
                    ),
                ]
            )
        }
        try Task.checkCancellation()
        let hasMemoryDetail = measurement.physicalFootprintBytes != nil
            || measurement.peakPhysicalFootprintBytes != nil
            || measurement.virtualMemoryBytes != nil
            || measurement.wiredMemoryBytes != nil
        let memory: PerformanceMemoryMetrics? = if hasMemoryDetail {
            try PerformanceMemoryMetrics(
                physicalFootprintBytes: measurement.physicalFootprintBytes,
                peakPhysicalFootprintBytes: measurement.peakPhysicalFootprintBytes,
                virtualMemoryBytes: measurement.virtualMemoryBytes,
                wiredMemoryBytes: measurement.wiredMemoryBytes
            )
        } else {
            nil
        }
        let hasProcessDetail = measurement.threadCount != nil
            || measurement.runningThreadCount != nil
            || measurement.fileDescriptorCount != nil
        let process: PerformanceProcessMetrics? = if hasProcessDetail {
            try PerformanceProcessMetrics(
                threadCount: measurement.threadCount,
                runningThreadCount: measurement.runningThreadCount,
                fileDescriptorCount: measurement.fileDescriptorCount
            )
        } else {
            nil
        }
        let diskIO: PerformanceDiskIOMetrics? = if measurement.diskReadBytes != nil
            || measurement.diskWrittenBytes != nil
            || measurement.diskReadBytesPerSecond != nil
            || measurement.diskWrittenBytesPerSecond != nil
        {
            try PerformanceDiskIOMetrics(
                readBytes: measurement.diskReadBytes,
                writtenBytes: measurement.diskWrittenBytes,
                readBytesPerSecond: measurement.diskReadBytesPerSecond,
                writtenBytesPerSecond: measurement.diskWrittenBytesPerSecond
            )
        } else {
            nil
        }
        let network: PerformanceNetworkMetrics? = if measurement.openSocketCount != nil
            || measurement.establishedConnectionCount != nil
        {
            try PerformanceNetworkMetrics(
                openSocketCount: measurement.openSocketCount,
                establishedConnectionCount: measurement.establishedConnectionCount
            )
        } else {
            nil
        }
        var diagnostics: [SafeDiagnostic] = [
            SafeDiagnostic(
                code: "ios_performance_network_throughput_unavailable",
                message: "libproc does not expose trustworthy per-process network byte throughput."
            ),
            SafeDiagnostic(
                code: "ios_performance_frames_unavailable",
                message: "The current iOS Simulator provider has no app-scoped frame timing source."
            ),
            SafeDiagnostic(
                code: "ios_performance_hang_unavailable",
                message: "The current iOS Simulator provider has no authoritative main-thread hang probe."
            ),
        ]
        if measurement.physicalFootprintBytes == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_memory_footprint_unavailable",
                    message: "libproc resource usage did not provide a physical memory footprint."
                )
            )
        }
        if diskIO == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_disk_io_unavailable",
                    message: "libproc resource usage did not provide process disk I/O counters."
                )
            )
        } else if (measurement.diskReadBytes != nil && measurement.diskReadBytesPerSecond == nil)
            || (measurement.diskWrittenBytes != nil && measurement.diskWrittenBytesPerSecond == nil)
        {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_disk_io_rate_unavailable",
                    message: "libproc disk I/O counters did not form a monotonic rate delta."
                )
            )
        }
        if measurement.fileDescriptorCount == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_file_descriptors_unavailable",
                    message: "libproc did not allow the process file descriptor table to be read."
                )
            )
        }
        if measurement.threadCount == nil || measurement.runningThreadCount == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_threads_unavailable",
                    message: "libproc omitted total or running thread observations."
                )
            )
        }
        if network == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_connections_unavailable",
                    message: "libproc did not provide a complete process network socket observation."
                )
            )
        }
        if process == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "ios_performance_process_detail_unavailable",
                    message: "libproc did not provide thread or file descriptor observations."
                )
            )
        }
        return PerformanceSample(
            context: context,
            capturedAt: Date(),
            applicationID: target.applicationID,
            selectedProcessID: processID,
            targetSource: target.source,
            metrics: try PerformanceMetrics(
                cpuPercent: measurement.cpuPercent,
                residentMemoryBytes: measurement.residentMemoryBytes,
                memory: memory,
                process: process,
                diskIO: diskIO,
                network: network
            ),
            diagnostics: diagnostics
        )
    }

    private func resolvePerformanceTarget(
        _ request: PerformanceSampleRequest,
        context: ToolSessionContext
    ) async throws -> IOSPerformanceTarget {
        if let processID = request.processID {
            return IOSPerformanceTarget(
                processID: processID,
                applicationID: request.applicationID,
                source: .explicitProcess
            )
        }
        if let applicationID = request.applicationID {
            do {
                let processID = try await resolveApplicationProcessID(
                    applicationID: applicationID,
                    context: context
                )
                return IOSPerformanceTarget(
                    processID: processID,
                    applicationID: applicationID,
                    source: .application
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TrailError where error.code == .applicationNotRunning {
                IOSSimulatorToolsLog.native.debug(
                    "Could not resolve performance bundle \(applicationID, privacy: .hash) on \(context.deviceID, privacy: .public); cause=\(error: error)"
                )
                return IOSPerformanceTarget(
                    processID: nil,
                    applicationID: applicationID,
                    source: .unresolved,
                    note: .applicationNotRunning
                )
            } catch {
                throw error
            }
        }

        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: [
                        "simctl", "spawn", context.deviceID.nativeIdentifier,
                        "log", "show", "--last", "10m", "--style", "compact",
                        "--predicate",
                        FrontBoardLineParser.logPredicate,
                    ],
                    outputLimitBytes: 16 * 1_024 * 1_024
                ),
                timeoutNanoseconds: max(1, policy.logBackfillTimeoutNanoseconds)
            )
            guard result.termination.succeeded else {
                IOSSimulatorToolsLog.native.debug(
                    "FrontBoard history exited unsuccessfully for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Could not inspect foreground applications in the iOS Simulator.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
                )
            }
            guard let foreground = FrontBoardLineParser.foregroundProcess(
                in: result.standardOutput.split(whereSeparator: \.isNewline).map(String.init)
            ) else {
                return IOSPerformanceTarget(
                    processID: nil,
                    applicationID: nil,
                    source: .unresolved,
                    note: .noForegroundProcess
                )
            }
            return IOSPerformanceTarget(
                processID: foreground.processID,
                applicationID: foreground.applicationID,
                source: .foreground
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch {
            IOSSimulatorToolsLog.native.debug(
                "Could not read FrontBoard history for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not inspect foreground applications in the iOS Simulator.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
    }

}

private struct IOSPerformanceTarget: Sendable {
    let processID: Int?
    let applicationID: String?
    let source: PerformanceTargetSource
    let note: PerformanceNote?

    init(
        processID: Int?,
        applicationID: String?,
        source: PerformanceTargetSource,
        note: PerformanceNote? = nil
    ) {
        self.processID = processID
        self.applicationID = applicationID
        self.source = source
        self.note = note
    }
}
