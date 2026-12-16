/// A stable Session state used by lifecycle instrumentation.
public enum RuntimeSessionLifecyclePhase: String, Sendable, Hashable, CaseIterable {
    case vacant
    case creating
    case ready
    case retiring
    case quarantined
    case closed
}

/// A lifecycle change with a closed vocabulary. Arbitrary labels never cross the logging boundary.
public enum RuntimeLifecycleTransition: Sendable, Hashable {
    case session(from: RuntimeSessionLifecyclePhase, to: RuntimeSessionLifecyclePhase)
    case leaseAcquired
    case leaseReleased
    case leaseReleaseStale
    case claimAcquired
    case claimReleased
    case quarantineRecoveryStarted
    case quarantineRecoveryFinished

    public var name: String {
        switch self {
        case let .session(from, to):
            "session.\(from.rawValue)_to_\(to.rawValue)"
        case .leaseAcquired:
            "lease.acquired"
        case .leaseReleased:
            "lease.released"
        case .leaseReleaseStale:
            "lease.release_stale"
        case .claimAcquired:
            "claim.acquired"
        case .claimReleased:
            "claim.released"
        case .quarantineRecoveryStarted:
            "quarantine.recovery_started"
        case .quarantineRecoveryFinished:
            "quarantine.recovery_finished"
        }
    }
}

/// Why a lifecycle operation reached its terminal outcome.
public enum RuntimeLifecycleTerminalReason: String, Sendable, Hashable, CaseIterable {
    case setupCompleted
    case setupFailed
    case leaseAcquired
    case leaseReleased
    case staleRelease
    case claimAcquired
    case claimReleased
    case cancelled
    case idleRetentionExpired
    case daemonShutdown
    case deviceTransition
    case invalidated
    case deviceChanged
    case runnerUnavailable
    case cleanupProven
    case cleanupUncertain
    case recoveryProven
    case recoveryFailed

    /// Whether a Session retired for this reason can be followed by another on the same device, so a video it was
    /// recording is worth holding open. Not when somebody is stopping the device or Trail.
    var leavesDeviceToContinue: Bool {
        switch self {
        case .runnerUnavailable, .deviceChanged, .invalidated: true
        default: false
        }
    }
}

/// The safe owner subset allowed in lifecycle events.
///
/// `clientInstanceID` and the caller-provided operation are deliberately excluded because they can
/// contain arbitrary user-controlled content.
public struct RuntimeLifecycleOwnerContext: Sendable, Hashable {
    public let ownerID: String
    public let clientKind: SessionClientKind

    public init(ownerID: String, clientKind: SessionClientKind) {
        self.ownerID = ownerID
        self.clientKind = clientKind
    }
}

public struct RuntimeLifecycleClaimContext: Sendable, Hashable {
    public let claimID: String
    public let kind: SessionClaimKind

    public init(claimID: String, kind: SessionClaimKind) {
        self.claimID = claimID
        self.kind = kind
    }
}

/// A terminal result containing codes only. Error messages and details are intentionally absent.
public struct RuntimeLifecycleTerminal: Sendable, Hashable {
    public let reason: RuntimeLifecycleTerminalReason
    public let errorCode: TrailErrorCode?
    public let causeCodes: [TrailErrorCode]
    public let resourceAbsenceProven: Bool?

    public init(
        reason: RuntimeLifecycleTerminalReason,
        errorCode: TrailErrorCode? = nil,
        causeCodes: [TrailErrorCode] = [],
        resourceAbsenceProven: Bool? = nil
    ) {
        self.reason = reason
        self.errorCode = errorCode
        self.causeCodes = causeCodes
        self.resourceAbsenceProven = resourceAbsenceProven
    }
}

/// A redaction-safe, structured record emitted by the Runtime lifecycle authority.
public struct RuntimeLifecycleEvent: Sendable, Hashable {
    public let timestampMonotonicNanoseconds: UInt64
    public let durationNanoseconds: UInt64?
    public let daemonBootID: String
    public let deviceID: DeviceID
    public let sessionID: String?
    public let generation: UInt64?
    public let correlationID: String
    public let owner: RuntimeLifecycleOwnerContext?
    public let leaseID: String?
    public let claim: RuntimeLifecycleClaimContext?
    public let transition: RuntimeLifecycleTransition
    public let terminal: RuntimeLifecycleTerminal?

    public init(
        timestampMonotonicNanoseconds: UInt64,
        durationNanoseconds: UInt64? = nil,
        daemonBootID: String,
        deviceID: DeviceID,
        sessionID: String? = nil,
        generation: UInt64? = nil,
        correlationID: String,
        owner: RuntimeLifecycleOwnerContext? = nil,
        leaseID: String? = nil,
        claim: RuntimeLifecycleClaimContext? = nil,
        transition: RuntimeLifecycleTransition,
        terminal: RuntimeLifecycleTerminal? = nil
    ) {
        self.timestampMonotonicNanoseconds = timestampMonotonicNanoseconds
        self.durationNanoseconds = durationNanoseconds
        self.daemonBootID = daemonBootID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.correlationID = correlationID
        self.owner = owner
        self.leaseID = leaseID
        self.claim = claim
        self.transition = transition
        self.terminal = terminal
    }
}

/// Synchronous by design: Session actors never suspend or surrender isolation while recording.
/// Implementations must be nonblocking and safe for calls from independent device actors.
public protocol RuntimeLifecycleEventSink: Sendable {
    func record(_ event: RuntimeLifecycleEvent)
}

public struct NoopRuntimeLifecycleEventSink: RuntimeLifecycleEventSink {
    public init() {}

    public func record(_: RuntimeLifecycleEvent) {}
}
