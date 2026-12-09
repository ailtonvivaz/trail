import Dispatch
import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    func samplePerformance(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext,
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()
        try validate(context)

        let scope = PerformanceSamplingScope(context: context, request: request)
        return try await performanceSamplingCoordinator.sample(in: scope) {
            try await self.collectPerformanceSample(request, for: context)
        }
    }

    private func collectPerformanceSample(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext,
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()
        let capturedAt = Date()
        let instance = try await requireInstance(for: context)
        let target = try await resolvePerformanceTarget(
            request,
            instance: instance,
            context: context,
        )
        try Task.checkCancellation()
        guard let processID = target.processID else {
            let sample = try PerformanceSample(
                context: context,
                capturedAt: capturedAt,
                applicationID: target.applicationID,
                selectedProcessID: nil,
                targetSource: .unresolved,
                metrics: PerformanceMetrics(),
                note: target.note ?? .noApplicationSelected,
                diagnostics: [
                    SafeDiagnostic(
                        code: "android_performance_target_unresolved",
                        message: "No Android application process was available for performance sampling."
                    ),
                ],
            )
            try Task.checkCancellation()
            try await confirmInstance(instance, for: context)
            try Task.checkCancellation()
            return sample
        }

        async let processObservation = sampleProcess(
            processID: processID,
            instance: instance,
            context: context,
        )
        async let memoryMeasurement = sampleMemory(
            target: target.memoryTarget,
            instance: instance,
            context: context,
        )
        async let frameMeasurement = sampleFrames(
            applicationID: target.applicationID,
            instance: instance,
            context: context,
        )
        let observed = try await (processObservation, memoryMeasurement, frameMeasurement)
        let memory: PerformanceMemoryMetrics? = if observed.1.isEmpty {
            nil
        } else {
            try PerformanceMemoryMetrics(
                totalPSSBytes: observed.1.totalPSSBytes,
                javaHeapBytes: observed.1.javaHeapBytes,
                nativeHeapBytes: observed.1.nativeHeapBytes,
                graphicsBytes: observed.1.graphicsBytes,
                codeBytes: observed.1.codeBytes,
                stackBytes: observed.1.stackBytes,
                systemBytes: observed.1.systemBytes,
            )
        }
        let frames: PerformanceFrameMetrics? = if let frame = observed.2 {
            try PerformanceFrameMetrics(
                jankPercent: frame.jankPercent,
                droppedFrameCount: frame.droppedFrameCount,
                totalFrameCount: frame.totalFrameCount,
                p50Milliseconds: frame.p50Milliseconds,
                p90Milliseconds: frame.p90Milliseconds,
                p95Milliseconds: frame.p95Milliseconds,
                p99Milliseconds: frame.p99Milliseconds,
            )
        } else {
            nil
        }
        let metrics = try PerformanceMetrics(
            cpuPercent: observed.0.cpuPercent,
            residentMemoryBytes: observed.1.totalPSSBytes,
            memory: memory,
            process: observed.0.process,
            diskIO: observed.0.diskIO,
            frames: frames,
        )
        try Task.checkCancellation()

        let note: PerformanceNote? = if metrics.cpuPercent == nil && metrics.residentMemoryBytes == nil {
            .metricsUnavailable
        } else if metrics.cpuPercent == nil || metrics.residentMemoryBytes == nil {
            .metricsPartial
        } else {
            nil
        }
        var diagnostics = observed.0.diagnostics
        if observed.1.isEmpty {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_memory_unavailable",
                    message: "dumpsys meminfo did not provide process memory observations."
                )
            )
        }
        if observed.1.totalPSSBytes == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_resident_memory_unavailable",
                    message: "dumpsys meminfo did not provide a TOTAL PSS observation."
                )
            )
        }
        if !observed.1.isEmpty,
           (observed.1.javaHeapBytes == nil
            || observed.1.nativeHeapBytes == nil
            || observed.1.graphicsBytes == nil
            || observed.1.codeBytes == nil
            || observed.1.stackBytes == nil
            || observed.1.systemBytes == nil)
        {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_memory_breakdown_partial",
                    message: "dumpsys meminfo omitted one or more process memory categories."
                )
            )
        }
        if frames == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: target.applicationID == nil
                        ? "android_performance_frames_require_application"
                        : "android_performance_frames_unavailable",
                    message: target.applicationID == nil
                        ? "Android frame timing requires an application identifier."
                        : "dumpsys gfxinfo did not provide recent rendered frame observations."
                )
            )
        } else if let frame = observed.2 {
            if frame.jankPercent == nil || frame.droppedFrameCount == nil {
                diagnostics.append(
                    SafeDiagnostic(
                        code: "android_performance_frame_jank_unavailable",
                        message: "dumpsys gfxinfo omitted jank or dropped-frame observations."
                    )
                )
            }
            if frame.p50Milliseconds == nil
                || frame.p90Milliseconds == nil
                || frame.p95Milliseconds == nil
                || frame.p99Milliseconds == nil
            {
                diagnostics.append(
                    SafeDiagnostic(
                        code: "android_performance_frame_percentiles_unavailable",
                        message: "dumpsys gfxinfo omitted one or more frame-time percentiles."
                    )
                )
            }
        }
        diagnostics.append(contentsOf: [
            SafeDiagnostic(
                code: "android_performance_network_unavailable",
                message: "The current Android native source cannot attribute network throughput or connections to this process reliably."
            ),
            SafeDiagnostic(
                code: "android_performance_hang_unavailable",
                message: "The current Android provider has no authoritative main-thread hang probe."
            ),
        ])
        let sample = PerformanceSample(
            context: context,
            capturedAt: capturedAt,
            applicationID: target.applicationID,
            selectedProcessID: processID,
            targetSource: target.source,
            metrics: metrics,
            note: note,
            diagnostics: diagnostics,
        )
        try await confirmInstance(instance, for: context)
        try Task.checkCancellation()
        return sample
    }

    private func resolvePerformanceTarget(
        _ request: PerformanceSampleRequest,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidPerformanceTarget {
        if let processID = request.processID {
            return AndroidPerformanceTarget(
                processID: processID,
                applicationID: request.applicationID,
                source: .explicitProcess,
                memoryTarget: String(processID),
            )
        }
        guard let applicationID = request.applicationID else {
            return AndroidPerformanceTarget(
                processID: nil,
                applicationID: nil,
                source: .unresolved,
                memoryTarget: "",
                note: .noApplicationSelected,
            )
        }
        guard let processID = try await resolveAndroidApplicationPID(
            applicationID,
            instance: instance,
            context: context,
        ) else {
            return AndroidPerformanceTarget(
                processID: nil,
                applicationID: applicationID,
                source: .unresolved,
                memoryTarget: applicationID,
                note: .applicationNotRunning,
            )
        }
        return AndroidPerformanceTarget(
            processID: processID,
            applicationID: applicationID,
            source: .application,
            memoryTarget: applicationID,
        )
    }

    private func sampleProcess(
        processID: Int,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidProcessPerformanceObservation {
        guard let first = try await readProcessSnapshot(
            processID: processID,
            instance: instance,
            context: context,
        ) else {
            return AndroidProcessPerformanceObservation(
                diagnostics: [
                    SafeDiagnostic(
                        code: "android_performance_process_unavailable",
                        message: "The Android process counters were unavailable or malformed."
                    ),
                ]
            )
        }
        let started = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(for: .milliseconds(100))
        guard let second = try await readProcessSnapshot(
            processID: processID,
            instance: instance,
            context: context,
        ) else {
            return AndroidProcessPerformanceObservation(
                diagnostics: [
                    SafeDiagnostic(
                        code: "android_performance_process_ended",
                        message: "The Android process ended during the bounded sampling window."
                    ),
                ]
            )
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        let process: PerformanceProcessMetrics? = if second.threadCount != nil
            || second.fileDescriptorCount != nil
        {
            try PerformanceProcessMetrics(
                threadCount: second.threadCount,
                fileDescriptorCount: second.fileDescriptorCount,
            )
        } else {
            nil
        }
        let hasDiskObservation = second.diskReadBytes != nil || second.diskWrittenBytes != nil
        let diskReadRate = AndroidPerformanceParsers.bytesPerSecond(
            from: first.diskReadBytes,
            to: second.diskReadBytes,
            elapsedNanoseconds: elapsed,
        )
        let diskWriteRate = AndroidPerformanceParsers.bytesPerSecond(
            from: first.diskWrittenBytes,
            to: second.diskWrittenBytes,
            elapsedNanoseconds: elapsed,
        )
        let diskIO: PerformanceDiskIOMetrics? = if hasDiskObservation {
            try PerformanceDiskIOMetrics(
                readBytes: second.diskReadBytes,
                writtenBytes: second.diskWrittenBytes,
                readBytesPerSecond: diskReadRate,
                writtenBytesPerSecond: diskWriteRate,
            )
        } else {
            nil
        }
        let cpuPercent = AndroidPerformanceParsers.cpuPercent(from: first.cpu, to: second.cpu)
        var diagnostics: [SafeDiagnostic] = []
        if cpuPercent == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_cpu_unavailable",
                    message: "The Android process or system CPU counters did not form a monotonic delta."
                )
            )
        }
        if second.fileDescriptorCount == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_file_descriptors_unavailable",
                    message: "The Android process file descriptor directory was not readable."
                )
            )
        }
        diagnostics.append(
            SafeDiagnostic(
                code: "android_performance_running_threads_unavailable",
                message: "The current Android process source does not distinguish running threads."
            )
        )
        if process == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_process_detail_unavailable",
                    message: "The Android process did not expose thread or file descriptor observations."
                )
            )
        }
        if diskIO == nil {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_disk_io_unavailable",
                    message: "The Android process I/O counters were not readable."
                )
            )
        } else if (second.diskReadBytes != nil && diskReadRate == nil)
            || (second.diskWrittenBytes != nil && diskWriteRate == nil)
        {
            diagnostics.append(
                SafeDiagnostic(
                    code: "android_performance_disk_io_rate_unavailable",
                    message: "The Android process I/O counters did not form a monotonic rate delta."
                )
            )
        }
        return AndroidProcessPerformanceObservation(
            cpuPercent: cpuPercent,
            process: process,
            diskIO: diskIO,
            diagnostics: diagnostics,
        )
    }

    private func readProcessSnapshot(
        processID: Int,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidProcessPerformanceSnapshot? {
        let result = try await runObservabilityADB(
            [
                "-s", instance.serial,
                "shell",
                "cat /proc/\(processID)/stat; echo '@@@'; cat /proc/stat; echo '@@@'; cat /proc/\(processID)/status 2>/dev/null; echo '@@@'; ls /proc/\(processID)/fd 2>/dev/null | wc -l; echo '@@@'; cat /proc/\(processID)/io 2>/dev/null; true",
            ],
            operation: "performance.cpu",
            deviceID: context.deviceID,
            outputLimitBytes: 512 * 1024,
        )
        guard result.termination.succeeded else {
            AndroidObservabilityLog.native.debug(
                "Android CPU snapshot command exited unsuccessfully.",
                [
                    "device": .public(context.deviceID),
                    "pid": .id(processID),
                    "termination": .private(String(describing: result.termination)),
                ]
            )
            return nil
        }
        guard let snapshot = AndroidPerformanceParsers.processSnapshot(result.standardOutput) else {
            AndroidObservabilityLog.native.debug(
                "Android CPU snapshot output was unavailable or malformed.",
                [
                    "device": .public(context.deviceID),
                    "pid": .id(processID),
                ]
            )
            return nil
        }
        return snapshot
    }

    private func sampleMemory(
        target: String,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidMemoryMeasurement {
        let result = try await runObservabilityADB(
            ["-s", instance.serial] + AndroidShellCommand("dumpsys", "meminfo", .value(target)).adbArguments,
            operation: "performance.memory",
            deviceID: context.deviceID,
            outputLimitBytes: 4 * 1024 * 1024,
        )
        guard result.termination.succeeded else {
            AndroidObservabilityLog.native.debug(
                "Android memory sampling command exited unsuccessfully.",
                [
                    "device": .public(context.deviceID),
                    "termination": .private(String(describing: result.termination)),
                ]
            )
            return AndroidMemoryMeasurement(
                totalPSSBytes: nil,
                javaHeapBytes: nil,
                nativeHeapBytes: nil,
                graphicsBytes: nil,
                codeBytes: nil,
                stackBytes: nil,
                systemBytes: nil,
            )
        }
        let measurement = AndroidPerformanceParsers.memory(result.standardOutput)
        guard !measurement.isEmpty else {
            AndroidObservabilityLog.native.debug(
                "Android memory sampling output omitted TOTAL PSS.",
                ["device": .public(context.deviceID)]
            )
            return measurement
        }
        return measurement
    }

    private func sampleFrames(
        applicationID: String?,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidFrameMeasurement? {
        guard let applicationID else { return nil }
        let result = try await runObservabilityADB(
            ["-s", instance.serial]
                + AndroidShellCommand("dumpsys", "gfxinfo", .value(applicationID), "framestats").adbArguments,
            operation: "performance.frames",
            deviceID: context.deviceID,
            outputLimitBytes: 8 * 1_024 * 1_024,
        )
        guard result.termination.succeeded else {
            AndroidObservabilityLog.native.debug(
                "Android frame sampling command exited unsuccessfully.",
                [
                    "device": .public(context.deviceID),
                    "termination": .private(String(describing: result.termination)),
                ]
            )
            return nil
        }
        return AndroidPerformanceParsers.frames(result.standardOutput)
    }
}

private struct AndroidProcessPerformanceObservation: Sendable {
    let cpuPercent: Double?
    let process: PerformanceProcessMetrics?
    let diskIO: PerformanceDiskIOMetrics?
    let diagnostics: [SafeDiagnostic]

    init(
        cpuPercent: Double? = nil,
        process: PerformanceProcessMetrics? = nil,
        diskIO: PerformanceDiskIOMetrics? = nil,
        diagnostics: [SafeDiagnostic]
    ) {
        self.cpuPercent = cpuPercent
        self.process = process
        self.diskIO = diskIO
        self.diagnostics = diagnostics
    }
}

private struct AndroidPerformanceTarget: Sendable {
    let processID: Int?
    let applicationID: String?
    let source: PerformanceTargetSource
    let memoryTarget: String
    let note: PerformanceNote?

    init(
        processID: Int?,
        applicationID: String?,
        source: PerformanceTargetSource,
        memoryTarget: String,
        note: PerformanceNote? = nil,
    ) {
        self.processID = processID
        self.applicationID = applicationID
        self.source = source
        self.memoryTarget = memoryTarget
        self.note = note
    }
}
