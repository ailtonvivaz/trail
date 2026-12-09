import Foundation
import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

/// CPU, memory and frame rate of a physical iPhone (T2-d), over the instruments hub (`sysmontap` and
/// `graphics.opengl`; a developer disk image must be mounted). One call opens both channels, waits for a couple of
/// samples (the first of a tap covers a short window), reads the target process' row and closes them: nothing keeps
/// running on the device afterwards.
///
/// What the device gives and the model keeps: CPU percent, resident memory, footprint and virtual memory, thread
/// count and cumulative disk bytes of the process. The frame rate and GPU memory are device-wide (not per app), and
/// `PerformanceFrameMetrics` has no frames-per-second field, so they ride in the diagnostics
/// (`ios_device_graphics_sample`).
/// A sample with neither an app nor a pid samples the Session's selected application (the app under test); with none
/// selected, or one that is not running, it is `unresolved`.
extension IOSDeviceToolsProvider: PerformanceToolProvider {
    public func samplePerformance(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let deviceID = context.deviceID
        let selectedApplicationID = request.applicationID == nil && request.processID == nil
            ? await Self.selectedApplicationID(context)
            : nil
        let reading = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .performance,
            operation: "sample",
            missing: .developerDiskImage,
            kind: .read
        ) { connection in
            try await Self.readPerformance(
                request,
                connection: connection,
                deviceID: deviceID,
                selectedApplicationID: selectedApplicationID
            )
        }
        try Task.checkCancellation()
        return PerformanceSample(
            context: context,
            capturedAt: now(),
            applicationID: reading.applicationID,
            selectedProcessID: reading.processID.map(Int.init),
            targetSource: reading.source,
            metrics: reading.metrics,
            note: reading.note,
            diagnostics: reading.diagnostics
        )
    }

    // MARK: Steps (take the connection, not the Session: tested with a fake)

    /// The Session's selected application, read before the platform borrow. A Session without application context
    /// leaves the target unresolved (the sample says so); it does not fail the sample.
    static func selectedApplicationID(_ context: ToolSessionContext) async -> String? {
        do {
            return try await context.access.applicationContextSnapshot().selectedApplicationID
        } catch {
            IOSDeviceToolsLog.state.debug(
                "No application context; the performance target stays unresolved device=\(context.deviceID.rawValue, privacy: .id) cause=\(error: error)"
            )
            return nil
        }
    }

    static func readPerformance(
        _ request: PerformanceSampleRequest,
        connection: any IOSDeviceStateToolsConnection,
        deviceID: DeviceID,
        selectedApplicationID: String? = nil,
        interval: UInt32 = 500,
        timeout: Duration = .seconds(8)
    ) async throws -> IOSDevicePerformanceReading {
        let target = try await resolvePerformanceTarget(
            request,
            connection: connection,
            deviceID: deviceID,
            selectedApplicationID: selectedApplicationID
        )
        guard let processID = target.processID else {
            return IOSDevicePerformanceReading(
                applicationID: target.applicationID,
                processID: nil,
                source: .unresolved,
                metrics: try PerformanceMetrics(),
                note: target.note,
                diagnostics: [
                    SafeDiagnostic(
                        code: "ios_device_performance_target_unresolved",
                        message: "No process of the physical iPhone was available for performance sampling."
                    ),
                ]
            )
        }

        let services = try connection.performanceServices()
        // Both channels at once; the frame rate is a bonus, so a failure of it is a diagnostic, not the sample's.
        async let graphicsOutcome = IOSDevicePerformanceSampling.collectResult(
            count: 2,
            timeout: timeout,
            open: { events in
                try await services.openGraphics(intervalMilliseconds: interval, events: events)
            },
            decode: IOSDeviceGraphicsSample.decode
        )
        let sysmon: [IOSDeviceSysmonSample]
        do {
            sysmon = try await IOSDevicePerformanceSampling.collect(
                count: 2,
                timeout: timeout,
                open: { events in
                    try await services.openSysmon(pid: processID, intervalMilliseconds: interval, events: events)
                },
                decode: IOSDeviceSysmonSample.decode
            )
        } catch {
            _ = await graphicsOutcome
            throw error
        }
        let graphics = await graphicsOutcome

        var diagnostics: [SafeDiagnostic] = []
        let metrics: PerformanceMetrics
        // The device delivers per-process rows only for some processes (physical iPhone: the sysmontap row is missing
        // while the system-wide CPU still arrives). Without the asked pid's row the per-process metrics stay nil and
        // are told by a diagnostic; nothing is reported as a zero.
        if let process = sysmon.last?.process, process.pid == processID {
            metrics = try IOSDevicePerformanceMapper.metrics(from: process)
            diagnostics += IOSDevicePerformanceMapper.missingMetricDiagnostics(for: process)
        } else {
            metrics = try PerformanceMetrics()
            diagnostics.append(SafeDiagnostic(
                code: "ios_device_process_metrics_unavailable",
                message: "The device does not deliver per-process CPU or memory for this process; system-wide values are shown."
            ))
        }
        if let system = sysmon.last?.system, let systemDiagnostic = IOSDevicePerformanceMapper.systemDiagnostic(for: system) {
            diagnostics.append(systemDiagnostic)
        }
        switch graphics {
        case let .success(samples):
            if let sample = samples.last {
                diagnostics.append(IOSDevicePerformanceMapper.graphicsDiagnostic(for: sample))
            }
        case let .failure(error):
            IOSDeviceToolsLog.state.debug(
                "the frame-rate channel gave no sample",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            diagnostics.append(SafeDiagnostic(
                code: "ios_device_graphics_unavailable",
                message: "The device gave no frame-rate sample."
            ))
        }
        diagnostics.append(SafeDiagnostic(
            code: "ios_device_performance_frames_device_wide",
            message: "Frame rate and GPU memory are read for the whole device, not for this process."
        ))
        return IOSDevicePerformanceReading(
            applicationID: target.applicationID,
            processID: processID,
            source: target.source,
            metrics: metrics,
            note: nil,
            diagnostics: diagnostics
        )
    }

    private static func resolvePerformanceTarget(
        _ request: PerformanceSampleRequest,
        connection: any IOSDeviceStateToolsConnection,
        deviceID: DeviceID,
        selectedApplicationID: String?
    ) async throws -> IOSDevicePerformanceTarget {
        if let processID = request.processID {
            return IOSDevicePerformanceTarget(
                processID: UInt32(clamping: processID),
                applicationID: request.applicationID,
                source: .explicitProcess
            )
        }
        guard let applicationID = request.applicationID ?? selectedApplicationID else {
            return IOSDevicePerformanceTarget(
                processID: nil,
                applicationID: nil,
                source: .unresolved,
                note: .noApplicationSelected
            )
        }
        let services = try connection.deviceServices()
        let apps = try await services.installedApps(includeHidden: true)
        let processes = try await services.runningProcesses()
        let resolved = IOSDeviceApplicationProcessResolver.resolve(
            bundleIdentifier: applicationID,
            apps: apps,
            processes: processes
        )
        guard resolved.isInstalled else {
            throw TrailError(
                code: .applicationNotInstalled,
                message: "The requested application is not installed on the physical iOS device.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
        guard let pid = resolved.pid else {
            return IOSDevicePerformanceTarget(
                processID: nil,
                applicationID: applicationID,
                source: .unresolved,
                note: .applicationNotRunning
            )
        }
        return IOSDevicePerformanceTarget(processID: pid, applicationID: applicationID, source: .application)
    }
}

private struct IOSDevicePerformanceTarget: Sendable {
    let processID: UInt32?
    let applicationID: String?
    let source: PerformanceTargetSource
    let note: PerformanceNote?

    init(processID: UInt32?, applicationID: String?, source: PerformanceTargetSource, note: PerformanceNote? = nil) {
        self.processID = processID
        self.applicationID = applicationID
        self.source = source
        self.note = note
    }
}

/// What one performance read found, before it is bound to a Session (`PerformanceSample` needs the context).
struct IOSDevicePerformanceReading: Sendable {
    let applicationID: String?
    let processID: UInt32?
    let source: PerformanceTargetSource
    let metrics: PerformanceMetrics
    let note: PerformanceNote?
    let diagnostics: [SafeDiagnostic]
}

/// Opens a sampling channel, collects up to `count` samples (or what arrives before `timeout`) and closes it.
enum IOSDevicePerformanceSampling {
    static func collect<Sample: Sendable>(
        count: Int,
        timeout: Duration,
        open: (@escaping @Sendable (IOSDeviceChannelEvent) -> Void) async throws -> any IOSDeviceChannel,
        decode: @escaping @Sendable (Data) throws -> Sample
    ) async throws -> [Sample] {
        let (stream, continuation) = AsyncThrowingStream<Sample, any Error>.makeStream()
        let channel = try await open { event in
            switch event {
            case let .element(data):
                do {
                    continuation.yield(try decode(data))
                } catch {
                    continuation.finish(throwing: IOSDeviceServiceFailure.other("A sample from the device could not be read."))
                }
            case let .ended(failure):
                continuation.finish(throwing: failure)
            case .issue:
                break
            }
        }
        // The time limit ends the stream like the device would: with what arrived.
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.finish()
        }
        var samples: [Sample] = []
        var failure: (any Error)?
        do {
            for try await sample in stream {
                samples.append(sample)
                if samples.count >= count { break }
            }
        } catch {
            failure = error
        }
        timer.cancel()
        do {
            try await channel.close()
        } catch {
            IOSDeviceToolsLog.state.debug(
                "a performance channel did not close cleanly",
                ["error.type": .type(of: error), "error": .error(error)]
            )
        }
        // A failure before the first sample is the call's failure; after some samples, what arrived is the answer.
        if let failure, samples.isEmpty { throw failure }
        return samples
    }

    static func collectResult<Sample: Sendable>(
        count: Int,
        timeout: Duration,
        open: (@escaping @Sendable (IOSDeviceChannelEvent) -> Void) async throws -> any IOSDeviceChannel,
        decode: @escaping @Sendable (Data) throws -> Sample
    ) async -> Result<[Sample], any Error> {
        do {
            return .success(try await collect(count: count, timeout: timeout, open: open, decode: decode))
        } catch {
            return .failure(error)
        }
    }
}

/// Sysmon and graphics samples as the model's metrics and diagnostics. Pure.
enum IOSDevicePerformanceMapper {
    static func metrics(from process: IOSDeviceSysmonSample.Process) throws -> PerformanceMetrics {
        let footprint = positive(process.physFootprintBytes)
        let virtual = positive(process.virtualBytes)
        let memory: PerformanceMemoryMetrics? = if footprint != nil || virtual != nil {
            try PerformanceMemoryMetrics(physicalFootprintBytes: footprint, virtualMemoryBytes: virtual)
        } else {
            nil
        }
        let processMetrics: PerformanceProcessMetrics? = if let threads = process.threadCount, threads > 0 {
            try PerformanceProcessMetrics(threadCount: threads)
        } else {
            nil
        }
        let diskIO: PerformanceDiskIOMetrics? = if process.diskReadBytes != nil || process.diskWrittenBytes != nil {
            try PerformanceDiskIOMetrics(readBytes: process.diskReadBytes, writtenBytes: process.diskWrittenBytes)
        } else {
            nil
        }
        return try PerformanceMetrics(
            cpuPercent: process.cpuUsage.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
            residentMemoryBytes: positive(process.residentBytes),
            memory: memory,
            process: processMetrics,
            diskIO: diskIO
        )
    }

    /// One diagnostic per kind of reading the device did not give, so a gap is told and never silent.
    static func missingMetricDiagnostics(for process: IOSDeviceSysmonSample.Process) -> [SafeDiagnostic] {
        var diagnostics: [SafeDiagnostic] = []
        if process.cpuUsage == nil {
            diagnostics.append(missing("cpu", "The device did not report the CPU use of the process."))
        }
        if positive(process.physFootprintBytes) == nil, positive(process.residentBytes) == nil {
            diagnostics.append(missing("memory", "The device did not report the memory of the process."))
        }
        if process.threadCount == nil {
            diagnostics.append(missing("threads", "The device did not report the thread count of the process."))
        }
        if process.diskReadBytes == nil, process.diskWrittenBytes == nil {
            diagnostics.append(missing("disk_io", "The device did not report the disk use of the process."))
        }
        return diagnostics
    }

    static func graphicsDiagnostic(for sample: IOSDeviceGraphicsSample) -> SafeDiagnostic {
        var fields = [
            DiagnosticField(key: "gpuInUseBytes", value: String(sample.gpuInUseBytes)),
            DiagnosticField(key: "gpuAllocatedBytes", value: String(sample.gpuAllocatedBytes)),
        ]
        if let fps = sample.fps {
            fields.insert(DiagnosticField(key: "framesPerSecond", value: String(format: "%.1f", fps)), at: 0)
        }
        return SafeDiagnostic(
            code: "ios_device_graphics_sample",
            message: "Frame rate and GPU memory of the whole device at the time of the sample.",
            fields: fields
        )
    }

    /// The device-wide CPU of a sysmontap sample, as a diagnostic (`PerformanceMetrics` has no system-wide CPU field).
    /// `nil` when the device left both counters out.
    static func systemDiagnostic(for system: IOSDeviceSysmonSample.System) -> SafeDiagnostic? {
        let load = system.cpuTotalLoad.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        guard load != nil || system.enabledCpus != nil else { return nil }
        var fields: [DiagnosticField] = []
        if let load {
            fields.append(DiagnosticField(key: "cpuTotalLoad", value: String(format: "%.1f", load)))
        }
        if let cpus = system.enabledCpus {
            fields.append(DiagnosticField(key: "enabledCpus", value: String(cpus)))
        }
        return SafeDiagnostic(
            code: "ios_device_system_sample",
            message: "Total CPU load of the whole device at the time of the sample.",
            fields: fields
        )
    }

    private static func positive(_ value: UInt64?) -> UInt64? {
        value.flatMap { $0 > 0 ? $0 : nil }
    }

    private static func missing(_ metric: String, _ message: String) -> SafeDiagnostic {
        SafeDiagnostic(
            code: "ios_device_performance_\(metric)_unavailable",
            message: message
        )
    }
}
