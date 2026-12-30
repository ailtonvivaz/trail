import Foundation

struct DesktopPerformanceCapability: Hashable, Sendable {
    let sample: DesktopToolOperationAvailability

    var canSample: Bool { sample.status == .ready }
    var isDegraded: Bool { sample.status == .degraded }
}

enum DesktopPerformanceTargetSource: String, Hashable, Sendable {
    case explicitProcess = "explicit_process"
    case application
    case foreground
    case unresolved
}

struct DesktopPerformanceSample: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let capturedAt: Date
    let applicationID: String
    let selectedProcessID: Int?
    let targetSource: DesktopPerformanceTargetSource
    let cpuPercent: Double?
    let residentMemoryBytes: UInt64?
    let details: DesktopPerformanceDetails
    let diagnosticNote: DesktopPerformanceNote?
    let correlationID: String

    /// The daemon can identify a running app without exposing its host process ID.
    var hasTarget: Bool {
        selectedProcessID != nil || (targetSource == .application && hasObservation)
    }

    var hasObservation: Bool {
        cpuPercent != nil || residentMemoryBytes != nil || details.hasObservation
    }

    init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        capturedAt: Date,
        applicationID: String,
        selectedProcessID: Int?,
        targetSource: DesktopPerformanceTargetSource,
        cpuPercent: Double?,
        residentMemoryBytes: UInt64?,
        details: DesktopPerformanceDetails = DesktopPerformanceDetails(),
        diagnosticNote: DesktopPerformanceNote?,
        correlationID: String
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAt = capturedAt
        self.applicationID = applicationID
        self.selectedProcessID = selectedProcessID
        self.targetSource = targetSource
        self.cpuPercent = cpuPercent
        self.residentMemoryBytes = residentMemoryBytes
        self.details = details
        self.diagnosticNote = diagnosticNote
        self.correlationID = correlationID
    }
}

struct DesktopPerformanceDetails: Hashable, Sendable {
    let memory: DesktopPerformanceMemoryMetrics?
    let process: DesktopPerformanceProcessMetrics?
    let diskIO: DesktopPerformanceDiskIOMetrics?
    let network: DesktopPerformanceNetworkMetrics?
    let frames: DesktopPerformanceFrameMetrics?
    let hang: DesktopPerformanceHangMetrics?
    let diagnostics: [DesktopPerformanceDiagnostic]

    init(
        memory: DesktopPerformanceMemoryMetrics? = nil,
        process: DesktopPerformanceProcessMetrics? = nil,
        diskIO: DesktopPerformanceDiskIOMetrics? = nil,
        network: DesktopPerformanceNetworkMetrics? = nil,
        frames: DesktopPerformanceFrameMetrics? = nil,
        hang: DesktopPerformanceHangMetrics? = nil,
        diagnostics: [DesktopPerformanceDiagnostic] = []
    ) {
        self.memory = memory
        self.process = process
        self.diskIO = diskIO
        self.network = network
        self.frames = frames
        self.hang = hang
        self.diagnostics = diagnostics
    }

    var hasObservation: Bool {
        memory != nil || process != nil || diskIO != nil || network != nil || frames != nil
            || hang != nil
    }
}

struct DesktopPerformanceMemoryMetrics: Hashable, Sendable {
    let physicalFootprintBytes: UInt64?
    let peakPhysicalFootprintBytes: UInt64?
    let virtualMemoryBytes: UInt64?
    let wiredMemoryBytes: UInt64?
    let totalPSSBytes: UInt64?
    let javaHeapBytes: UInt64?
    let nativeHeapBytes: UInt64?
    let graphicsBytes: UInt64?
    let codeBytes: UInt64?
    let stackBytes: UInt64?
    let systemBytes: UInt64?
}

struct DesktopPerformanceProcessMetrics: Hashable, Sendable {
    let threadCount: Int?
    let runningThreadCount: Int?
    let fileDescriptorCount: Int?
}

struct DesktopPerformanceDiskIOMetrics: Hashable, Sendable {
    let readBytes: UInt64?
    let writtenBytes: UInt64?
    let readBytesPerSecond: Double?
    let writtenBytesPerSecond: Double?
}

struct DesktopPerformanceNetworkMetrics: Hashable, Sendable {
    let receivedBytesPerSecond: Double?
    let sentBytesPerSecond: Double?
    let openSocketCount: Int?
    let establishedConnectionCount: Int?
}

struct DesktopPerformanceFrameMetrics: Hashable, Sendable {
    let jankPercent: Double?
    let droppedFrameCount: Int?
    let totalFrameCount: Int?
    let p50Milliseconds: Double?
    let p90Milliseconds: Double?
    let p95Milliseconds: Double?
    let p99Milliseconds: Double?
    let frameDeadlineMilliseconds: Double?
    let refreshRateHz: Double?
}

enum DesktopPerformanceHangState: String, Hashable, Sendable {
    case responsive
    case stale
    case hung
}

struct DesktopPerformanceHangMetrics: Hashable, Sendable {
    let state: DesktopPerformanceHangState
    let observedStallMilliseconds: Double?
    let reasonCode: String?
}

/// Why a sample has no or partial observation. The daemon sends a stable `code` and
/// an English `message`; the screen shows the Desktop's own text for a known code and the daemon's
/// English message only for a code it does not know.
struct DesktopPerformanceNote: Hashable, Sendable {
    let code: String?
    let message: String

    var localizedMessage: LocalizedStringResource? {
        switch code {
        case "application_not_running": "performance.note.application_not_running"
        case "no_application_selected": "performance.note.no_application_selected"
        case "no_foreground_process": "performance.note.no_foreground_process"
        case "process_unavailable": "performance.note.process_unavailable"
        case "metrics_unavailable": "performance.note.metrics_unavailable"
        case "metrics_partial": "performance.note.metrics_partial"
        default: nil
        }
    }
}

struct DesktopPerformanceDiagnostic: Identifiable, Hashable, Sendable {
    let code: String
    let message: String

    var id: String { "\(code)|\(message)" }

    /// Unknown sampler codes fall back to the daemon’s English message.
    var localizedMessage: LocalizedStringResource? {
        switch code {
        case "ios_performance_target_unresolved": "performance.diagnostic.ios_device_performance_target_unresolved"
        case "ios_performance_process_unavailable": "performance.note.process_unavailable"
        case "ios_performance_network_throughput_unavailable": "performance.diagnostic.ios_performance_network_throughput_unavailable"
        case "ios_performance_frames_unavailable": "performance.diagnostic.ios_performance_frames_unavailable"
        case "ios_performance_hang_unavailable": "performance.diagnostic.ios_performance_hang_unavailable"
        case "ios_performance_memory_footprint_unavailable": "performance.diagnostic.ios_performance_memory_footprint_unavailable"
        case "ios_performance_disk_io_unavailable": "performance.diagnostic.ios_device_performance_disk_io_unavailable"
        case "ios_performance_disk_io_rate_unavailable": "performance.diagnostic.android_performance_disk_io_rate_unavailable"
        case "ios_performance_file_descriptors_unavailable": "performance.diagnostic.android_performance_file_descriptors_unavailable"
        case "ios_performance_threads_unavailable": "performance.diagnostic.ios_performance_threads_unavailable"
        case "ios_performance_connections_unavailable": "performance.diagnostic.ios_performance_connections_unavailable"
        case "ios_performance_process_detail_unavailable": "performance.diagnostic.android_performance_process_detail_unavailable"
        case "ios_device_performance_target_unresolved": "performance.diagnostic.ios_device_performance_target_unresolved"
        case "ios_device_process_metrics_unavailable": "performance.diagnostic.ios_device_process_metrics_unavailable"
        case "ios_device_performance_cpu_unavailable": "performance.diagnostic.ios_device_performance_cpu_unavailable"
        case "ios_device_performance_memory_unavailable": "performance.diagnostic.ios_device_performance_memory_unavailable"
        case "ios_device_performance_threads_unavailable": "performance.diagnostic.ios_device_performance_threads_unavailable"
        case "ios_device_performance_disk_io_unavailable": "performance.diagnostic.ios_device_performance_disk_io_unavailable"
        case "ios_device_graphics_unavailable": "performance.diagnostic.ios_device_graphics_unavailable"
        case "ios_device_performance_frames_device_wide": "performance.diagnostic.ios_device_performance_frames_device_wide"
        case "ios_device_graphics_sample": "performance.diagnostic.ios_device_graphics_sample"
        case "ios_device_system_sample": "performance.diagnostic.ios_device_system_sample"
        case "android_performance_target_unresolved": "performance.diagnostic.android_performance_target_unresolved"
        case "android_performance_memory_unavailable": "performance.diagnostic.android_performance_memory_unavailable"
        case "android_performance_resident_memory_unavailable": "performance.diagnostic.android_performance_resident_memory_unavailable"
        case "android_performance_memory_breakdown_partial": "performance.diagnostic.android_performance_memory_breakdown_partial"
        case "android_performance_frames_require_application": "performance.diagnostic.android_performance_frames_require_application"
        case "android_performance_frames_unavailable": "performance.diagnostic.android_performance_frames_unavailable"
        case "android_performance_frame_jank_unavailable": "performance.diagnostic.android_performance_frame_jank_unavailable"
        case "android_performance_frame_percentiles_unavailable": "performance.diagnostic.android_performance_frame_percentiles_unavailable"
        case "android_performance_network_unavailable": "performance.diagnostic.android_performance_network_unavailable"
        case "android_performance_hang_unavailable": "performance.diagnostic.android_performance_hang_unavailable"
        case "android_performance_process_unavailable": "performance.diagnostic.android_performance_process_unavailable"
        case "android_performance_process_ended": "performance.diagnostic.android_performance_process_ended"
        case "android_performance_cpu_unavailable": "performance.diagnostic.android_performance_cpu_unavailable"
        case "android_performance_file_descriptors_unavailable": "performance.diagnostic.android_performance_file_descriptors_unavailable"
        case "android_performance_running_threads_unavailable": "performance.diagnostic.android_performance_running_threads_unavailable"
        case "android_performance_process_detail_unavailable": "performance.diagnostic.android_performance_process_detail_unavailable"
        case "android_performance_disk_io_unavailable": "performance.diagnostic.android_performance_disk_io_unavailable"
        case "android_performance_disk_io_rate_unavailable": "performance.diagnostic.android_performance_disk_io_rate_unavailable"
        default: nil
        }
    }
}

struct DesktopPerformanceEpoch: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
    let generation: UInt64
    let processID: Int?
}

struct DesktopPerformancePoint: Identifiable, Hashable, Sendable {
    let id: UInt64
    let capturedAt: Date
    let cpuPercent: Double?
    let residentMemoryBytes: UInt64?
    let details: DesktopPerformanceDetails
    let epoch: DesktopPerformanceEpoch
}

enum DesktopPerformanceMetric: CaseIterable, Hashable, Sendable {
    case cpu
    case memory
    case jank
    case frameP95
    case diskReadRate
    case diskWriteRate
    case networkReceiveRate
    case networkSendRate
}

struct DesktopPerformanceChartPoint: Identifiable, Hashable, Sendable {
    let sourceID: UInt64
    let capturedAt: Date
    let value: Double
    let segment: Int

    var id: UInt64 { sourceID }
}

struct DesktopPerformanceStatistics: Hashable, Sendable {
    let current: Double?
    let minimum: Double?
    let average: Double?
    let maximum: Double?

    init(values: [Double?]) {
        current = values.last.flatMap { $0 }
        let observed: [Double] = values.compactMap { value -> Double? in
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        minimum = observed.min()
        maximum = observed.max()
        average = observed.isEmpty ? nil : observed.reduce(0, +) / Double(observed.count)
    }
}

struct DesktopPerformanceHistory: Hashable, Sendable {
    enum AppendResult: Hashable, Sendable {
        case inserted
        case resetAndInserted
        case ignoredMissingProcess
    }

    let capacity: Int
    private(set) var points: [DesktopPerformancePoint]
    private(set) var epoch: DesktopPerformanceEpoch?
    private var nextPointID: UInt64

    init(capacity: Int = 180) {
        precondition(capacity > 0)
        self.capacity = capacity
        points = []
        points.reserveCapacity(capacity)
        epoch = nil
        nextPointID = 0
    }

    @discardableResult
    mutating func append(_ sample: DesktopPerformanceSample) -> AppendResult {
        guard sample.hasTarget else {
            return .ignoredMissingProcess
        }

        let nextEpoch = DesktopPerformanceEpoch(
            deviceID: sample.deviceID,
            applicationID: sample.applicationID,
            generation: sample.generation,
            processID: sample.selectedProcessID
        )
        let didChangeEpoch = epoch.map { $0 != nextEpoch } ?? false
        if didChangeEpoch {
            points.removeAll(keepingCapacity: true)
        }
        epoch = nextEpoch

        nextPointID &+= 1
        points.append(DesktopPerformancePoint(
            id: nextPointID,
            capturedAt: sample.capturedAt,
            cpuPercent: sample.cpuPercent,
            residentMemoryBytes: sample.residentMemoryBytes,
            details: sample.details,
            epoch: nextEpoch
        ))
        if points.count > capacity {
            points.removeFirst(points.count - capacity)
        }
        return didChangeEpoch ? .resetAndInserted : .inserted
    }

    mutating func clear() {
        points.removeAll(keepingCapacity: true)
    }

    mutating func reset() {
        points.removeAll(keepingCapacity: true)
        epoch = nil
    }

    func statistics(for metric: DesktopPerformanceMetric) -> DesktopPerformanceStatistics {
        DesktopPerformanceStatistics(values: points.map { $0.value(for: metric) })
    }

    func chartPoints(for metric: DesktopPerformanceMetric) -> [DesktopPerformanceChartPoint] {
        Self.chartPoints(points: points, metric: metric)
    }

    static func chartPoints(
        points: [DesktopPerformancePoint],
        metric: DesktopPerformanceMetric
    ) -> [DesktopPerformanceChartPoint] {
        var segment = 0
        var wasGap = true
        return points.compactMap { point in
            guard let value = point.value(for: metric), value.isFinite, value >= 0 else {
                wasGap = true
                return nil
            }
            if wasGap {
                segment += 1
                wasGap = false
            }
            return DesktopPerformanceChartPoint(
                sourceID: point.id,
                capturedAt: point.capturedAt,
                value: value,
                segment: segment
            )
        }
    }
}

extension DesktopPerformancePoint {
    func value(for metric: DesktopPerformanceMetric) -> Double? {
        switch metric {
        case .cpu:
            cpuPercent
        case .memory:
            // `map(Double.init)` picks `Double(bitPattern:)` for a UInt64 and reads ~1e-316.
            residentMemoryBytes.map { Double($0) }
        case .jank:
            details.frames?.jankPercent
        case .frameP95:
            details.frames?.p95Milliseconds
        case .diskReadRate:
            details.diskIO?.readBytesPerSecond
        case .diskWriteRate:
            details.diskIO?.writtenBytesPerSecond
        case .networkReceiveRate:
            details.network?.receivedBytesPerSecond
        case .networkSendRate:
            details.network?.sentBytesPerSecond
        }
    }
}

enum PerformancePresentationState: Hashable, Sendable {
    case idle
    case requiresApplication
    case loading
    case live
    case paused
    case retrying(attempt: Int, error: PresentationError)
    case noData
    case unavailable(PresentationError)
    case failed(PresentationError)
}
