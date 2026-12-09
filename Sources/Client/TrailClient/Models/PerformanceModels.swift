import Foundation

public enum PerformanceTargetSource: String, Codable, Hashable, Sendable {
    case explicitProcess = "explicit_process"
    case application
    case foreground
    case unresolved
}

public struct PerformanceMetrics: Codable, Hashable, Sendable {
    public let cpuPercent: Double?
    public let residentMemoryBytes: UInt64?
    public let memory: PerformanceMemoryMetrics?
    public let process: PerformanceProcessMetrics?
    public let diskIO: PerformanceDiskIOMetrics?
    public let network: PerformanceNetworkMetrics?
    public let frames: PerformanceFrameMetrics?
    public let hang: PerformanceHangMetrics?

    public init(
        cpuPercent: Double? = nil,
        residentMemoryBytes: UInt64? = nil,
        memory: PerformanceMemoryMetrics? = nil,
        process: PerformanceProcessMetrics? = nil,
        diskIO: PerformanceDiskIOMetrics? = nil,
        network: PerformanceNetworkMetrics? = nil,
        frames: PerformanceFrameMetrics? = nil,
        hang: PerformanceHangMetrics? = nil
    ) {
        self.cpuPercent = cpuPercent
        self.residentMemoryBytes = residentMemoryBytes
        self.memory = memory
        self.process = process
        self.diskIO = diskIO
        self.network = network
        self.frames = frames
        self.hang = hang
    }

    private enum CodingKeys: String, CodingKey {
        case cpuPercent, residentMemoryBytes, memory, process, network, frames, hang
        case diskIO = "diskIo"
    }
}

public struct PerformanceMemoryMetrics: Codable, Hashable, Sendable {
    public let physicalFootprintBytes: UInt64?
    public let peakPhysicalFootprintBytes: UInt64?
    public let virtualMemoryBytes: UInt64?
    public let wiredMemoryBytes: UInt64?
    public let totalPSSBytes: UInt64?
    public let javaHeapBytes: UInt64?
    public let nativeHeapBytes: UInt64?
    public let graphicsBytes: UInt64?
    public let codeBytes: UInt64?
    public let stackBytes: UInt64?
    public let systemBytes: UInt64?

    public init(
        physicalFootprintBytes: UInt64? = nil,
        peakPhysicalFootprintBytes: UInt64? = nil,
        virtualMemoryBytes: UInt64? = nil,
        wiredMemoryBytes: UInt64? = nil,
        totalPSSBytes: UInt64? = nil,
        javaHeapBytes: UInt64? = nil,
        nativeHeapBytes: UInt64? = nil,
        graphicsBytes: UInt64? = nil,
        codeBytes: UInt64? = nil,
        stackBytes: UInt64? = nil,
        systemBytes: UInt64? = nil
    ) {
        self.physicalFootprintBytes = physicalFootprintBytes
        self.peakPhysicalFootprintBytes = peakPhysicalFootprintBytes
        self.virtualMemoryBytes = virtualMemoryBytes
        self.wiredMemoryBytes = wiredMemoryBytes
        self.totalPSSBytes = totalPSSBytes
        self.javaHeapBytes = javaHeapBytes
        self.nativeHeapBytes = nativeHeapBytes
        self.graphicsBytes = graphicsBytes
        self.codeBytes = codeBytes
        self.stackBytes = stackBytes
        self.systemBytes = systemBytes
    }
}

public struct PerformanceProcessMetrics: Codable, Hashable, Sendable {
    public let threadCount: Int?
    public let runningThreadCount: Int?
    public let fileDescriptorCount: Int?

    public init(threadCount: Int?, runningThreadCount: Int?, fileDescriptorCount: Int?) {
        self.threadCount = threadCount
        self.runningThreadCount = runningThreadCount
        self.fileDescriptorCount = fileDescriptorCount
    }
}

public struct PerformanceDiskIOMetrics: Codable, Hashable, Sendable {
    public let readBytes: UInt64?
    public let writtenBytes: UInt64?
    public let readBytesPerSecond: Double?
    public let writtenBytesPerSecond: Double?

    public init(
        readBytes: UInt64?,
        writtenBytes: UInt64?,
        readBytesPerSecond: Double?,
        writtenBytesPerSecond: Double?
    ) {
        self.readBytes = readBytes
        self.writtenBytes = writtenBytes
        self.readBytesPerSecond = readBytesPerSecond
        self.writtenBytesPerSecond = writtenBytesPerSecond
    }
}

public struct PerformanceNetworkMetrics: Codable, Hashable, Sendable {
    public let receivedBytesPerSecond: Double?
    public let sentBytesPerSecond: Double?
    public let openSocketCount: Int?
    public let establishedConnectionCount: Int?

    public init(
        receivedBytesPerSecond: Double?,
        sentBytesPerSecond: Double?,
        openSocketCount: Int?,
        establishedConnectionCount: Int?
    ) {
        self.receivedBytesPerSecond = receivedBytesPerSecond
        self.sentBytesPerSecond = sentBytesPerSecond
        self.openSocketCount = openSocketCount
        self.establishedConnectionCount = establishedConnectionCount
    }
}

public struct PerformanceFrameMetrics: Codable, Hashable, Sendable {
    public let jankPercent: Double?
    public let droppedFrameCount: Int?
    public let totalFrameCount: Int?
    public let p50Milliseconds: Double?
    public let p90Milliseconds: Double?
    public let p95Milliseconds: Double?
    public let p99Milliseconds: Double?
    public let frameDeadlineMilliseconds: Double?
    public let refreshRateHz: Double?

    public init(
        jankPercent: Double?,
        droppedFrameCount: Int?,
        totalFrameCount: Int?,
        p50Milliseconds: Double?,
        p90Milliseconds: Double?,
        p95Milliseconds: Double?,
        p99Milliseconds: Double?,
        frameDeadlineMilliseconds: Double?,
        refreshRateHz: Double?
    ) {
        self.jankPercent = jankPercent
        self.droppedFrameCount = droppedFrameCount
        self.totalFrameCount = totalFrameCount
        self.p50Milliseconds = p50Milliseconds
        self.p90Milliseconds = p90Milliseconds
        self.p95Milliseconds = p95Milliseconds
        self.p99Milliseconds = p99Milliseconds
        self.frameDeadlineMilliseconds = frameDeadlineMilliseconds
        self.refreshRateHz = refreshRateHz
    }
}

public enum PerformanceHangState: String, Codable, Hashable, Sendable {
    case responsive
    case stale
    case hung
}

public struct PerformanceHangMetrics: Codable, Hashable, Sendable {
    public let state: PerformanceHangState
    public let observedStallMilliseconds: Double?
    public let reasonCode: String?

    public init(
        state: PerformanceHangState,
        observedStallMilliseconds: Double?,
        reasonCode: String?
    ) {
        self.state = state
        self.observedStallMilliseconds = observedStallMilliseconds
        self.reasonCode = reasonCode
    }
}

public struct PerformanceSample: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let capturedAt: Date
    public let applicationID: String?
    public let selectedProcessID: Int?
    public let targetSource: PerformanceTargetSource
    public let metrics: PerformanceMetrics
    public let note: String?
    /// Stable code behind `note`: clients map it to
    /// their own text and show `note` only for a code they do not know.
    public let noteCode: String?
    public let diagnostics: [SafeDiagnostic]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        capturedAt: Date,
        applicationID: String?,
        selectedProcessID: Int?,
        targetSource: PerformanceTargetSource,
        metrics: PerformanceMetrics,
        note: String?,
        noteCode: String? = nil,
        diagnostics: [SafeDiagnostic] = [],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAt = capturedAt
        self.applicationID = applicationID
        self.selectedProcessID = selectedProcessID
        self.targetSource = targetSource
        self.metrics = metrics
        self.note = note
        self.noteCode = noteCode
        self.diagnostics = diagnostics
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, capturedAt
        case applicationID = "applicationId"
        case selectedProcessID = "selectedProcessId"
        case targetSource, metrics, note, noteCode, diagnostics, metadata
    }
}
