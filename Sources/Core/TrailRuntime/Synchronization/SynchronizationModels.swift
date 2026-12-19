public struct ObservationReference: Codable, Sendable, Hashable {
    public let snapshotID: String
    public let deviceID: DeviceID
    public let applicationID: String
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let semanticFingerprint: String

    public init(
        snapshotID: String,
        deviceID: DeviceID,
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
}

public enum SynchronizationMode: String, Codable, Sendable, Hashable, CaseIterable {
    case dispatch
    case change
    case settled
    /// Explicit waits only: wait for one element condition (D7). Never an input
    /// completion — the implicit wait before a tap is out of scope.
    case element
}

public enum SynchronizationSignal: String, Codable, Sendable, Hashable, CaseIterable {
    case semantic
    case visual
    case semanticAndVisual

    public var includesSemantic: Bool { self != .visual }
    public var includesVisual: Bool { self != .semantic }
}

public enum SynchronizationTerminal: String, Codable, Sendable, Hashable, CaseIterable {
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
    public static let defaultVisualDifferenceThresholdPermille: UInt16 = 20
}

public struct InputCompletionPolicy: Codable, Sendable, Hashable {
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
        timeoutMilliseconds: UInt64 = 10_000,
        pollIntervalMilliseconds: UInt64 = 100,
        quietWindowMilliseconds: UInt64 = 300,
        visualDifferenceThresholdPermille: UInt16 = SynchronizationLimits.defaultVisualDifferenceThresholdPermille
    ) throws {
        if let applicationID {
            _ = try PerceptionRequest(applicationID: applicationID)
        }
        guard timeoutMilliseconds > 0,
              timeoutMilliseconds <= SynchronizationLimits.maximumTimeoutMilliseconds
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Synchronization timeout must be in 1...60000 milliseconds."
            )
        }
        guard pollIntervalMilliseconds >= SynchronizationLimits.minimumPollIntervalMilliseconds,
              pollIntervalMilliseconds <= SynchronizationLimits.maximumPollIntervalMilliseconds,
              pollIntervalMilliseconds <= timeoutMilliseconds
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Synchronization poll interval is outside its bounded timeout."
            )
        }
        guard quietWindowMilliseconds > 0,
              quietWindowMilliseconds <= SynchronizationLimits.maximumQuietWindowMilliseconds,
              quietWindowMilliseconds <= timeoutMilliseconds
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Synchronization quiet window is outside its bounded timeout."
            )
        }
        guard visualDifferenceThresholdPermille > 0,
              visualDifferenceThresholdPermille <= VisualObservationLimits.maximumDifferencePermille
        else {
            throw TrailError(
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
        timeoutMilliseconds: 10_000,
        pollIntervalMilliseconds: 100,
        quietWindowMilliseconds: 300,
        visualDifferenceThresholdPermille: SynchronizationLimits.defaultVisualDifferenceThresholdPermille
    )

    public var timeoutNanoseconds: UInt64 { timeoutMilliseconds * 1_000_000 }

    /// This policy watching only the semantic signal; `nil` when it has none to fall back on.
    func droppingVisualSignal() -> InputCompletionPolicy? {
        guard signal.includesSemantic, signal.includesVisual else { return nil }
        return InputCompletionPolicy(
            uncheckedMode: mode,
            signal: .semantic,
            applicationID: applicationID,
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds,
            quietWindowMilliseconds: quietWindowMilliseconds,
            visualDifferenceThresholdPermille: visualDifferenceThresholdPermille
        )
    }

    var pollIntervalNanoseconds: UInt64 { pollIntervalMilliseconds * 1_000_000 }
    var quietWindowNanoseconds: UInt64 { quietWindowMilliseconds * 1_000_000 }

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

public struct SynchronizationTiming: Codable, Sendable, Hashable {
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

public struct SynchronizationResult: Sendable, Hashable {
    public let mode: SynchronizationMode
    public let signal: SynchronizationSignal
    public let terminal: SynchronizationTerminal
    public let changed: Bool
    public let observationCount: Int
    public let baseline: ObservationReference?
    public let terminalSnapshot: PerceptionSnapshot?
    public let visualBaseline: VisualObservationReference?
    public let terminalVisualObservation: VisualObservation?
    public let timing: SynchronizationTiming
    public let failureCode: TrailErrorCode?
    /// The failure spared the Session (see `TrailError.sparesSession`): the Runner was contained
    /// or the read was abandoned with its Runner kept; the observation failed, the Session did not.
    public let failureContained: Bool
    /// The element wait's answer: only when `mode` is `element`, and whenever a read completed.
    public let element: ElementWaitOutcome?

    /// The last screen read during the wait. With no completed observation, the wire evidence
    /// can still hold the baseline, including when Home succeeded by leaving the application.
    public var snapshotAfterSettling: PerceptionSnapshot? {
        observationCount > 0 ? terminalSnapshot : nil
    }

    public init(
        mode: SynchronizationMode,
        signal: SynchronizationSignal = .semantic,
        terminal: SynchronizationTerminal,
        changed: Bool,
        observationCount: Int,
        baseline: ObservationReference? = nil,
        terminalSnapshot: PerceptionSnapshot? = nil,
        visualBaseline: VisualObservationReference? = nil,
        terminalVisualObservation: VisualObservation? = nil,
        timing: SynchronizationTiming,
        failureCode: TrailErrorCode? = nil,
        failureContained: Bool = false,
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
        self.failureContained = failureContained
        self.element = element
    }
}

public struct SynchronizationWaitRequest: Sendable, Hashable {
    public let applicationID: String?
    public let policy: InputCompletionPolicy
    public let baseline: ObservationReference?
    public let visualBaseline: VisualObservationReference?
    /// The element condition of an `element` wait; present exactly when `policy.mode` is
    /// `element`.
    public let element: ElementWaitCondition?

    public init(
        applicationID: String? = nil,
        policy: InputCompletionPolicy,
        baseline: ObservationReference? = nil,
        visualBaseline: VisualObservationReference? = nil,
        element: ElementWaitCondition? = nil
    ) throws {
        if let applicationID {
            _ = try PerceptionRequest(applicationID: applicationID)
        }
        guard policy.mode != .dispatch else {
            throw TrailError(
                code: .invalidArgument,
                message: "An explicit wait requires change, settled or element mode."
            )
        }
        guard (policy.mode == .element) == (element != nil) else {
            throw TrailError(
                code: .invalidArgument,
                message: "An element condition goes with element mode, and element mode needs one."
            )
        }
        if policy.mode == .element {
            guard policy.signal == .semantic, baseline == nil, visualBaseline == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An element wait reads the element itself; it takes no signal or baseline."
                )
            }
        }
        if let policyApplicationID = policy.applicationID,
           policyApplicationID != applicationID
        {
            throw TrailError(
                code: .invalidArgument,
                message: "Wait application identifiers must agree."
            )
        }
        self.applicationID = applicationID
        self.policy = policy
        self.baseline = baseline
        self.visualBaseline = visualBaseline
        self.element = element
    }
}
