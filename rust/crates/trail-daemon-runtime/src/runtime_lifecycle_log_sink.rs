//! The Runtime's lifecycle events in the daemon's log.

use trail_logging::{Area, LogField, LogLevel, LogValue, Logger};
use trail_stream::{RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleTerminalReason};

static LOG: Logger = Logger::new(Area::Daemon, "runtime-lifecycle");

/// Production sink for the Runtime's structurally redacted lifecycle events.
///
/// The Runtime owns the event vocabulary and the redaction boundary. This only maps that closed
/// vocabulary to log levels and scalar fields: error messages, the operation names callers give,
/// client instance identifiers and arbitrary details are never logged.
#[derive(Debug, Clone, Copy, Default)]
pub struct RuntimeLifecycleLogSink;

impl RuntimeLifecycleEventSink for RuntimeLifecycleLogSink {
    fn record(&self, event: RuntimeLifecycleEvent) {
        if let Some(level) = level(&event) {
            LOG.log(level, "Trail Runtime lifecycle transition", &fields(&event));
        }
    }
}

/// `None` for the transitions that happen on every action (a lease or a claim taken and given
/// back): written out they would push everything else out of the log file.
fn level(event: &RuntimeLifecycleEvent) -> Option<LogLevel> {
    use RuntimeLifecycleTerminalReason as Reason;
    match event.terminal.as_ref().map(|terminal| terminal.reason) {
        Some(Reason::SetupFailed | Reason::CleanupUncertain | Reason::RecoveryFailed | Reason::RunnerUnavailable) => {
            Some(LogLevel::Warning)
        }
        Some(Reason::StaleRelease) => Some(LogLevel::Notice),
        Some(Reason::LeaseAcquired | Reason::LeaseReleased | Reason::ClaimAcquired | Reason::ClaimReleased) => None,
        Some(
            Reason::SetupCompleted
            | Reason::Cancelled
            | Reason::IdleRetentionExpired
            | Reason::DaemonShutdown
            | Reason::Invalidated
            | Reason::DeviceChanged
            | Reason::DeviceTransition
            | Reason::CleanupProven
            | Reason::RecoveryProven,
        )
        | None => Some(LogLevel::Debug),
    }
}

fn fields(event: &RuntimeLifecycleEvent) -> Vec<LogField> {
    let mut fields = vec![
        ("transition", LogValue::private(event.transition.name())),
        ("device", LogValue::public(event.device_id.clone())),
        ("cid", LogValue::id(&event.correlation_id)),
        ("boot", LogValue::id(&event.daemon_boot_id)),
        ("monotonic.ns", LogValue::public(event.timestamp_monotonic_nanoseconds)),
    ];
    if let Some(duration) = event.duration_nanoseconds {
        fields.push(("duration.ns", LogValue::public(duration)));
    }
    if let Some(session_id) = &event.session_id {
        fields.push(("session", LogValue::id(session_id)));
    }
    if let Some(generation) = event.generation {
        fields.push(("generation", LogValue::public(generation)));
    }
    if let Some(owner) = &event.owner {
        fields.push(("owner", LogValue::id(&owner.owner_id)));
        fields.push(("owner.kind", LogValue::public(owner.client_kind.as_str())));
    }
    if let Some(lease_id) = &event.lease_id {
        fields.push(("lease", LogValue::id(lease_id)));
    }
    if let Some(claim) = &event.claim {
        fields.push(("claim", LogValue::id(&claim.claim_id)));
        fields.push(("claim.kind", LogValue::public(claim.kind.as_str())));
    }
    if let Some(terminal) = &event.terminal {
        fields.push(("reason", LogValue::public(terminal.reason.as_str())));
        if let Some(code) = terminal.error_code {
            fields.push(("error.code", LogValue::public(code)));
        }
        if !terminal.cause_codes.is_empty() {
            let codes: Vec<_> = terminal.cause_codes.iter().map(|code| code.as_str()).collect();
            fields.push(("cause.codes", LogValue::private(codes.join(","))));
        }
        if let Some(proven) = terminal.resource_absence_proven {
            fields.push(("absence.proven", LogValue::public(proven)));
        }
    }
    fields
}

#[cfg(test)]
mod tests {
    use trail_base::{DeviceId, TrailErrorCode};
    use trail_runtime::{SessionClaimKind, SessionClientKind};
    use trail_stream::{
        RuntimeLifecycleClaimContext, RuntimeLifecycleOwnerContext, RuntimeLifecycleTerminal,
        RuntimeLifecycleTransition, RuntimeSessionLifecyclePhase,
    };

    use super::*;

    fn event(transition: RuntimeLifecycleTransition, terminal: RuntimeLifecycleTerminal) -> RuntimeLifecycleEvent {
        RuntimeLifecycleEvent {
            timestamp_monotonic_nanoseconds: 10,
            duration_nanoseconds: Some(5),
            daemon_boot_id: "daemon-test".to_owned(),
            device_id: DeviceId::parse("ios-simulator:lifecycle-test").unwrap(),
            session_id: Some("session-test".to_owned()),
            generation: Some(1),
            correlation_id: "correlation-test".to_owned(),
            owner: Some(RuntimeLifecycleOwnerContext {
                owner_id: "owner-test".to_owned(),
                client_kind: SessionClientKind::Test,
            }),
            lease_id: Some("lease-test".to_owned()),
            claim: Some(RuntimeLifecycleClaimContext {
                claim_id: "claim-test".to_owned(),
                kind: SessionClaimKind::RunnerMaintenance,
            }),
            transition,
            terminal: Some(terminal),
        }
    }

    fn failed(to: RuntimeSessionLifecyclePhase, error_code: TrailErrorCode) -> RuntimeLifecycleEvent {
        let from = RuntimeSessionLifecyclePhase::Creating;
        event(
            RuntimeLifecycleTransition::Session { from, to },
            RuntimeLifecycleTerminal {
                reason: RuntimeLifecycleTerminalReason::SetupFailed,
                error_code: Some(error_code),
                cause_codes: vec![TrailErrorCode::Timeout],
                resource_absence_proven: Some(false),
            },
        )
    }

    #[test]
    fn severity_tells_routine_stale_and_failed_outcomes_apart() {
        let with = |transition, reason| event(transition, RuntimeLifecycleTerminal::new(reason));
        let routine = with(RuntimeLifecycleTransition::LeaseAcquired, RuntimeLifecycleTerminalReason::LeaseAcquired);
        let stale = with(RuntimeLifecycleTransition::LeaseReleaseStale, RuntimeLifecycleTerminalReason::StaleRelease);
        // Taken and given back on every action: never written.
        assert_eq!(level(&routine), None);
        assert_eq!(level(&stale), Some(LogLevel::Notice));
        let failed = failed(RuntimeSessionLifecyclePhase::Vacant, TrailErrorCode::RunnerUnavailable);
        assert_eq!(level(&failed), Some(LogLevel::Warning));
    }

    #[test]
    fn the_fields_are_the_runtimes_redacted_schema() {
        let event = failed(RuntimeSessionLifecyclePhase::Quarantined, TrailErrorCode::RunnerBuildFailed);
        let names: Vec<_> = fields(&event).into_iter().map(|(name, _)| name).collect();
        assert_eq!(
            names,
            [
                "transition",
                "device",
                "cid",
                "boot",
                "monotonic.ns",
                "duration.ns",
                "session",
                "generation",
                "owner",
                "owner.kind",
                "lease",
                "claim",
                "claim.kind",
                "reason",
                "error.code",
                "cause.codes",
                "absence.proven",
            ]
        );
    }
}
