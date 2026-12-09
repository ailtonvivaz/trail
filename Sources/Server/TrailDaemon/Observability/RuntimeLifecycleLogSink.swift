import TrailRuntime

/// Production sink for the Runtime's structurally redacted lifecycle events.
///
/// The Runtime owns the event vocabulary and redaction boundary. This adapter only maps that
/// closed vocabulary to log levels and scalar fields; it never logs error messages,
/// caller-provided operation names, client instance identifiers, or arbitrary details. Every
/// field is therefore public: there is nothing of the app under test in one.
struct RuntimeLifecycleLogSink: RuntimeLifecycleEventSink {
    private let logger: TrailLogger

    init(logger: TrailLogger = TrailLogger(.daemon, "runtime-lifecycle")) {
        self.logger = logger
    }

    func record(_ event: RuntimeLifecycleEvent) {
        guard let level = Self.level(for: event) else { return }
        logger.log(level, "Trail Runtime lifecycle transition", Self.fields(for: event))
    }

    /// `nil` for the transitions that happen on every action (a lease or a claim taken and
    /// given back): written out they would push everything else out of the log file.
    static func level(for event: RuntimeLifecycleEvent) -> TrailLogLevel? {
        switch event.terminal?.reason {
        case .setupFailed, .cleanupUncertain, .recoveryFailed, .runnerUnavailable:
            .warning
        case .staleRelease:
            .notice
        case .leaseAcquired, .leaseReleased, .claimAcquired, .claimReleased:
            nil
        case .setupCompleted, .cancelled, .idleRetentionExpired, .daemonShutdown,
             .invalidated, .deviceChanged, .deviceTransition, .cleanupProven,
             .recoveryProven, .none:
            .debug
        }
    }

    static func fields(for event: RuntimeLifecycleEvent) -> TrailLogFields {
        var fields: TrailLogFields = [
            "transition": .private(event.transition.name),
            "device": .public(event.deviceID),
            "cid": .id(event.correlationID),
            "boot": .id(event.daemonBootID),
            "monotonic.ns": .public(event.timestampMonotonicNanoseconds),
        ]

        if let duration = event.durationNanoseconds {
            fields.append("duration.ns", .public(duration))
        }
        if let sessionID = event.sessionID {
            fields.append("session", .id(sessionID))
        }
        if let generation = event.generation {
            fields.append("generation", .public(generation))
        }
        if let owner = event.owner {
            fields.append("owner", .id(owner.ownerID))
            fields.append("owner.kind", .public(owner.clientKind))
        }
        if let leaseID = event.leaseID {
            fields.append("lease", .id(leaseID))
        }
        if let claim = event.claim {
            fields.append("claim", .id(claim.claimID))
            fields.append("claim.kind", .public(claim.kind))
        }
        if let terminal = event.terminal {
            fields.append("reason", .public(terminal.reason))
            if let errorCode = terminal.errorCode {
                fields.append("error.code", .public(errorCode))
            }
            if !terminal.causeCodes.isEmpty {
                fields.append("cause.codes", .private(terminal.causeCodes.map(\.rawValue).joined(separator: ",")))
            }
            if let absenceProven = terminal.resourceAbsenceProven {
                fields.append("absence.proven", .public(absenceProven))
            }
        }

        return fields
    }
}
