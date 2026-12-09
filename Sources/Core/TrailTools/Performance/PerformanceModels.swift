import Foundation
import TrailRuntime

public enum PerformanceTargetSource: String, Codable, Hashable, Sendable {
    case explicitProcess = "explicit_process"
    case application
    case foreground
    case unresolved
}

/// Why a sample has no (or partial) observation, as a stable code the Desktop maps to its own text.
/// CLI and MCP show `text`, in English.
public enum PerformanceNote: String, Codable, Hashable, Sendable, CaseIterable {
    /// The named application has no running process.
    case applicationNotRunning = "application_not_running"
    /// The Session has no selected application and the request named none.
    case noApplicationSelected = "no_application_selected"
    /// No foreground application process could be found.
    case noForegroundProcess = "no_foreground_process"
    /// The process ended, or the platform could not sample it.
    case processUnavailable = "process_unavailable"
    /// The platform reported neither CPU nor memory for the process.
    case metricsUnavailable = "metrics_unavailable"
    /// The platform reported only some of the process metrics.
    case metricsPartial = "metrics_partial"

    /// The English text for CLI, MCP and logs.
    public var text: String {
        switch self {
        case .applicationNotRunning: "The requested application is not running."
        case .noApplicationSelected: "No application is selected in the Session; name an application or a process."
        case .noForegroundProcess: "No foreground application process was available to sample."
        case .processUnavailable: "The resolved process ended or could not be sampled."
        case .metricsUnavailable: "The resolved process could not be sampled."
        case .metricsPartial: "Some process metrics were unavailable."
        }
    }
}

public struct PerformanceSampleRequest: Codable, Hashable, Sendable {
    public let applicationID: String?
    public let processID: Int?

    public init(applicationID: String? = nil, processID: Int? = nil) throws {
        if let applicationID {
            _ = try LogFollowRequest(scope: .application, applicationID: applicationID)
        }
        guard processID.map({ $0 > 0 }) ?? true else {
            throw TrailError(
                code: .invalidArgument,
                message: "A performance process ID must be positive.",
                details: [.init(key: "field", value: "processId")]
            )
        }
        self.applicationID = applicationID
        self.processID = processID
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case processID = "processId"
    }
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
    ) throws {
        guard cpuPercent.map({ $0.isFinite && $0 >= 0 }) ?? true,
              residentMemoryBytes.map({ $0 > 0 }) ?? true
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance metrics must be finite positive observations."
            )
        }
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
        case cpuPercent, residentMemoryBytes, memory, process
        case diskIO = "diskIo"
        case network, frames, hang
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
    ) throws {
        let requiredPositive = [
            physicalFootprintBytes,
            peakPhysicalFootprintBytes,
            virtualMemoryBytes,
            totalPSSBytes,
        ]
        let observedBreakdown = [
            wiredMemoryBytes,
            javaHeapBytes,
            nativeHeapBytes,
            graphicsBytes,
            codeBytes,
            stackBytes,
            systemBytes,
        ]
        guard (requiredPositive + observedBreakdown).contains(where: { $0 != nil }),
              requiredPositive.allSatisfy({ $0.map { $0 > 0 } ?? true }),
              peakPhysicalFootprintBytes.map({ peak in
                  physicalFootprintBytes.map { peak >= $0 } ?? true
              }) ?? true
        else {
            throw Self.invalid("memory")
        }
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

    private static func invalid(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "Performance memory metrics must contain valid observations.",
            details: [.init(key: "field", value: field)]
        )
    }
}

public struct PerformanceProcessMetrics: Codable, Hashable, Sendable {
    public let threadCount: Int?
    public let runningThreadCount: Int?
    public let fileDescriptorCount: Int?

    public init(
        threadCount: Int? = nil,
        runningThreadCount: Int? = nil,
        fileDescriptorCount: Int? = nil
    ) throws {
        guard threadCount != nil || runningThreadCount != nil || fileDescriptorCount != nil,
              threadCount.map({ $0 > 0 }) ?? true,
              runningThreadCount.map({ $0 >= 0 }) ?? true,
              fileDescriptorCount.map({ $0 >= 0 }) ?? true,
              runningThreadCount.map({ running in
                  threadCount.map { running <= $0 } ?? true
              }) ?? true
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance process metrics must contain valid observed counts.",
                details: [.init(key: "field", value: "process")]
            )
        }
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
        readBytes: UInt64? = nil,
        writtenBytes: UInt64? = nil,
        readBytesPerSecond: Double? = nil,
        writtenBytesPerSecond: Double? = nil
    ) throws {
        let counters = [readBytes, writtenBytes]
        let rates = [readBytesPerSecond, writtenBytesPerSecond]
        guard counters.contains(where: { $0 != nil }) || rates.contains(where: { $0 != nil }),
              rates.allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance disk I/O metrics must contain finite observations.",
                details: [.init(key: "field", value: "diskIo")]
            )
        }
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
        receivedBytesPerSecond: Double? = nil,
        sentBytesPerSecond: Double? = nil,
        openSocketCount: Int? = nil,
        establishedConnectionCount: Int? = nil
    ) throws {
        let rates = [receivedBytesPerSecond, sentBytesPerSecond]
        guard rates.contains(where: { $0 != nil })
            || openSocketCount != nil
            || establishedConnectionCount != nil,
            rates.allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true }),
            openSocketCount.map({ $0 >= 0 }) ?? true,
            establishedConnectionCount.map({ $0 >= 0 }) ?? true,
            establishedConnectionCount.map({ established in
                openSocketCount.map { established <= $0 } ?? true
            }) ?? true
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance network metrics must contain finite observations.",
                details: [.init(key: "field", value: "network")]
            )
        }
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
        jankPercent: Double? = nil,
        droppedFrameCount: Int? = nil,
        totalFrameCount: Int? = nil,
        p50Milliseconds: Double? = nil,
        p90Milliseconds: Double? = nil,
        p95Milliseconds: Double? = nil,
        p99Milliseconds: Double? = nil,
        frameDeadlineMilliseconds: Double? = nil,
        refreshRateHz: Double? = nil
    ) throws {
        let durations = [
            p50Milliseconds,
            p90Milliseconds,
            p95Milliseconds,
            p99Milliseconds,
            frameDeadlineMilliseconds,
            refreshRateHz,
        ]
        let containsObservation = jankPercent != nil
            || droppedFrameCount != nil
            || totalFrameCount != nil
            || durations.contains(where: { $0 != nil })
        let orderedPercentiles = [p50Milliseconds, p90Milliseconds, p95Milliseconds, p99Milliseconds]
            .compactMap { $0 }
        guard containsObservation,
              jankPercent.map({ $0.isFinite && (0 ... 100).contains($0) }) ?? true,
              droppedFrameCount.map({ $0 >= 0 }) ?? true,
              totalFrameCount.map({ $0 > 0 }) ?? true,
              droppedFrameCount.map({ dropped in totalFrameCount.map { dropped <= $0 } ?? true }) ?? true,
              durations.allSatisfy({ $0.map { $0.isFinite && $0 > 0 } ?? true }),
              zip(orderedPercentiles, orderedPercentiles.dropFirst()).allSatisfy({ pair in
                  pair.0 <= pair.1
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance frame metrics must contain valid observations.",
                details: [.init(key: "field", value: "frames")]
            )
        }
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
        observedStallMilliseconds: Double? = nil,
        reasonCode: String? = nil
    ) throws {
        guard observedStallMilliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              reasonCode.map({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }) ?? true
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Performance hang metrics must contain valid observations.",
                details: [.init(key: "field", value: "hang")]
            )
        }
        self.state = state
        self.observedStallMilliseconds = observedStallMilliseconds
        self.reasonCode = reasonCode
    }
}

public struct PerformanceSample: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let capturedAt: Date
    public let applicationID: String?
    public let selectedProcessID: Int?
    public let targetSource: PerformanceTargetSource
    public let metrics: PerformanceMetrics
    /// The English text of `noteCode`.
    public var note: String? { noteCode?.text }
    public let noteCode: PerformanceNote?
    public let diagnostics: [SafeDiagnostic]

    public init(
        context: ToolSessionContext,
        capturedAt: Date,
        applicationID: String?,
        selectedProcessID: Int?,
        targetSource: PerformanceTargetSource,
        metrics: PerformanceMetrics,
        note: PerformanceNote? = nil,
        diagnostics: [SafeDiagnostic] = []
    ) {
        self.deviceID = context.deviceID
        self.sessionID = context.sessionID
        self.generation = context.generation
        self.capturedAt = capturedAt
        self.applicationID = applicationID
        self.selectedProcessID = selectedProcessID
        self.targetSource = targetSource
        self.metrics = metrics
        self.noteCode = note
        self.diagnostics = diagnostics
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, capturedAt
        case applicationID = "applicationId"
        case selectedProcessID = "selectedProcessId"
        case targetSource, metrics, noteCode, diagnostics
    }
}
