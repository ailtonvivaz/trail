import Foundation

public enum SynchronizationMode: String, Codable, Hashable, Sendable, CaseIterable {
    case dispatch
    case change
    case settled
    /// Explicit waits only: one element condition. An input refuses it.
    case element
}

public enum SynchronizationSignal: String, Codable, Hashable, Sendable, CaseIterable {
    case semantic
    case visual
    case semanticAndVisual

    public var includesSemantic: Bool { self != .visual }
    public var includesVisual: Bool { self != .semantic }
}

public enum SynchronizationTerminal: String, Codable, Hashable, Sendable, CaseIterable {
    case changed
    case settled
    /// The element condition of an `element` wait held.
    case satisfied
    case timedOut
    case failed
}

public enum SynchronizationLimits {
    public static let maximumTimeoutMilliseconds: UInt64 = 60_000
    public static let minimumPollIntervalMilliseconds: UInt64 = 10
    public static let maximumPollIntervalMilliseconds: UInt64 = 5_000
    public static let maximumQuietWindowMilliseconds: UInt64 = 10_000
    public static let maximumVisualDifferenceThresholdPermille: UInt16 = 1_000
    public static let defaultVisualDifferenceThresholdPermille: UInt16 = 20
    public static let defaultTimeoutMilliseconds: UInt64 = 10_000
    public static let defaultPollIntervalMilliseconds: UInt64 = 100
    public static let defaultQuietWindowMilliseconds: UInt64 = 300
}

public struct InputCompletionPolicy: Codable, Hashable, Sendable {
    public let mode: SynchronizationMode
    public let signal: SynchronizationSignal
    public let applicationID: String?
    public let timeoutMilliseconds: UInt64
    public let pollIntervalMilliseconds: UInt64
    public let quietWindowMilliseconds: UInt64
    public let visualDifferenceThresholdPermille: UInt16

    public init(
        mode: SynchronizationMode,
        signal: SynchronizationSignal = .semantic,
        applicationID: String? = nil,
        timeoutMilliseconds: UInt64 = SynchronizationLimits.defaultTimeoutMilliseconds,
        pollIntervalMilliseconds: UInt64 = SynchronizationLimits.defaultPollIntervalMilliseconds,
        quietWindowMilliseconds: UInt64 = SynchronizationLimits.defaultQuietWindowMilliseconds,
        visualDifferenceThresholdPermille: UInt16 = SynchronizationLimits.defaultVisualDifferenceThresholdPermille
    ) throws {
        if let applicationID {
            try Self.validateApplicationID(applicationID)
        }
        guard timeoutMilliseconds > 0,
              timeoutMilliseconds <= SynchronizationLimits.maximumTimeoutMilliseconds
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Synchronization timeout must be in 1...60000 milliseconds."
            )
        }
        guard pollIntervalMilliseconds >= SynchronizationLimits.minimumPollIntervalMilliseconds,
              pollIntervalMilliseconds <= SynchronizationLimits.maximumPollIntervalMilliseconds,
              pollIntervalMilliseconds <= timeoutMilliseconds
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Synchronization poll interval is outside its bounded timeout."
            )
        }
        guard quietWindowMilliseconds > 0,
              quietWindowMilliseconds <= SynchronizationLimits.maximumQuietWindowMilliseconds,
              quietWindowMilliseconds <= timeoutMilliseconds
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Synchronization quiet window is outside its bounded timeout."
            )
        }
        guard visualDifferenceThresholdPermille > 0,
              visualDifferenceThresholdPermille <= SynchronizationLimits.maximumVisualDifferenceThresholdPermille
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Visual synchronization threshold must be in 1...1000 permille."
            )
        }
        self.mode = mode
        self.signal = signal
        self.applicationID = applicationID
        self.timeoutMilliseconds = timeoutMilliseconds
        self.pollIntervalMilliseconds = pollIntervalMilliseconds
        self.quietWindowMilliseconds = quietWindowMilliseconds
        self.visualDifferenceThresholdPermille = visualDifferenceThresholdPermille
    }

    public static let dispatch = InputCompletionPolicy(
        uncheckedMode: .dispatch,
        signal: .semantic,
        applicationID: nil,
        timeoutMilliseconds: SynchronizationLimits.defaultTimeoutMilliseconds,
        pollIntervalMilliseconds: SynchronizationLimits.defaultPollIntervalMilliseconds,
        quietWindowMilliseconds: SynchronizationLimits.defaultQuietWindowMilliseconds,
        visualDifferenceThresholdPermille: SynchronizationLimits.defaultVisualDifferenceThresholdPermille
    )

    private init(
        uncheckedMode mode: SynchronizationMode,
        signal: SynchronizationSignal,
        applicationID: String?,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64,
        quietWindowMilliseconds: UInt64,
        visualDifferenceThresholdPermille: UInt16
    ) {
        self.mode = mode
        self.signal = signal
        self.applicationID = applicationID
        self.timeoutMilliseconds = timeoutMilliseconds
        self.pollIntervalMilliseconds = pollIntervalMilliseconds
        self.quietWindowMilliseconds = quietWindowMilliseconds
        self.visualDifferenceThresholdPermille = visualDifferenceThresholdPermille
    }

    private static func validateApplicationID(_ applicationID: String) throws {
        let normalized = applicationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized == applicationID,
              !normalized.isEmpty,
              normalized.lengthOfBytes(using: .utf8) <= 255,
              normalized.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The synchronization application ID is invalid."
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case signal
        case applicationID = "applicationId"
        case timeoutMilliseconds
        case pollIntervalMilliseconds
        case quietWindowMilliseconds
        case visualDifferenceThresholdPermille
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            mode: container.decode(SynchronizationMode.self, forKey: .mode),
            signal: container.decodeIfPresent(SynchronizationSignal.self, forKey: .signal) ?? .semantic,
            applicationID: container.decodeIfPresent(String.self, forKey: .applicationID),
            timeoutMilliseconds: container.decode(UInt64.self, forKey: .timeoutMilliseconds),
            pollIntervalMilliseconds: container.decode(UInt64.self, forKey: .pollIntervalMilliseconds),
            quietWindowMilliseconds: container.decode(UInt64.self, forKey: .quietWindowMilliseconds),
            visualDifferenceThresholdPermille: container.decodeIfPresent(
                UInt16.self,
                forKey: .visualDifferenceThresholdPermille
            ) ?? SynchronizationLimits.defaultVisualDifferenceThresholdPermille
        )
    }
}

public struct ObservationReference: Codable, Hashable, Sendable {
    public let snapshotID: String
    public let deviceID: String
    public let applicationID: String
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let semanticFingerprint: String

    public init(
        snapshotID: String,
        deviceID: String,
        applicationID: String,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        semanticFingerprint: String
    ) {
        self.snapshotID = snapshotID
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.sessionID = sessionID
        self.generation = generation
        self.mutationSequence = mutationSequence
        self.semanticFingerprint = semanticFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case snapshotID = "snapshotId"
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case sessionID = "sessionId"
        case generation
        case mutationSequence
        case semanticFingerprint
    }
}

public struct VisualObservationReference: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let epoch: UInt64
    public let sequence: UInt64
    public let fingerprint: String

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        epoch: UInt64,
        sequence: UInt64,
        fingerprint: String
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.mutationSequence = mutationSequence
        self.epoch = epoch
        self.sequence = sequence
        self.fingerprint = fingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case mutationSequence
        case epoch
        case sequence
        case fingerprint
    }
}

public struct SynchronizationTiming: Codable, Hashable, Sendable {
    public let firstChangeNanoseconds: UInt64?
    public let settleNanoseconds: UInt64?
    public let totalNanoseconds: UInt64

    public init(
        firstChangeNanoseconds: UInt64?,
        settleNanoseconds: UInt64?,
        totalNanoseconds: UInt64
    ) {
        self.firstChangeNanoseconds = firstChangeNanoseconds
        self.settleNanoseconds = settleNanoseconds
        self.totalNanoseconds = totalNanoseconds
    }
}

public struct SynchronizationResult: Codable, Hashable, Sendable {
    public let mode: SynchronizationMode
    public let signal: SynchronizationSignal
    public let terminal: SynchronizationTerminal
    public let changed: Bool
    public let observationCount: Int
    public let baseline: ObservationReference?
    public let terminalSnapshot: PerceptionSnapshot?
    public let visualBaseline: VisualObservationReference?
    public let terminalVisualObservation: VisualObservationReference?
    public let timing: SynchronizationTiming
    public let failureCode: TrailClientErrorCode?
    /// The element wait's answer: only when `mode` is `element`, and whenever a read completed.
    public let element: ElementWaitOutcome?

    public init(
        mode: SynchronizationMode,
        signal: SynchronizationSignal = .semantic,
        terminal: SynchronizationTerminal,
        changed: Bool,
        observationCount: Int,
        baseline: ObservationReference? = nil,
        terminalSnapshot: PerceptionSnapshot? = nil,
        visualBaseline: VisualObservationReference? = nil,
        terminalVisualObservation: VisualObservationReference? = nil,
        timing: SynchronizationTiming,
        failureCode: TrailClientErrorCode? = nil,
        element: ElementWaitOutcome? = nil
    ) {
        self.mode = mode
        self.signal = signal
        self.terminal = terminal
        self.changed = changed
        self.observationCount = observationCount
        self.baseline = baseline
        self.terminalSnapshot = terminalSnapshot
        self.visualBaseline = visualBaseline
        self.terminalVisualObservation = terminalVisualObservation
        self.timing = timing
        self.failureCode = failureCode
        self.element = element
    }
}

public struct SynchronizationWaitResult: Codable, Hashable, Sendable {
    public let synchronization: SynchronizationResult
    public let metadata: ResponseMetadata

    public init(synchronization: SynchronizationResult, metadata: ResponseMetadata) {
        self.synchronization = synchronization
        self.metadata = metadata
    }
}
