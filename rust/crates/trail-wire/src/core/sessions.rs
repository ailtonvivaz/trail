//! Sessions, probes, shutdown and the kind a client says it is.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    SessionClaimKind, SessionClaimSnapshot, SessionClientKind, SessionHealth,
    SessionLifecycleState, SessionOwnerSnapshot, SessionSnapshot,
};

use crate::core::devices::{client_kind, device_lock, session_readiness};
use crate::core::errors::error_code;
use crate::core::inputs::{DaemonSessionProbeResult, SessionHoldReleaseReason};
use crate::core::mapping::{clamped, same_variants};
use crate::core::metadata::metadata;

pub fn session_list(
    source: &[SessionSnapshot],
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SessionListResponse {
    api::SessionListResponse {
        sessions: source.iter().map(session).collect(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn probe(
    source: &DaemonSessionProbeResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SessionProbeResponse {
    api::SessionProbeResponse {
        session: session(&source.session),
        released: source.released,
        round_trip_milliseconds: source.ping.round_trip_nanoseconds as f64 / 1_000_000.0,
        device_lock: source.device_lock.map(device_lock),
        metadata: metadata(correlation_id, version),
    }
}

pub fn session(source: &SessionSnapshot) -> api::SessionSnapshot {
    api::SessionSnapshot {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        daemon_boot_id: source.daemon_boot_id.clone(),
        generation: clamped(source.generation),
        boot_identity: source.boot_identity.clone(),
        state: session_state(source.state),
        readiness: session_readiness(source.readiness),
        owners: source.owners.iter().map(owner).collect(),
        claims: source.claims.iter().map(claim).collect(),
        refcount: clamped(source.refcount),
        health: session_health(source.health),
        created_monotonic_nanoseconds: clamped(source.created_monotonic_nanoseconds),
        idle_since_monotonic_nanoseconds: source.idle_since_monotonic_nanoseconds.map(clamped),
        last_failure: source.last_failure.map(error_code),
        stale_release_count: clamped(source.stale_release_count),
    }
}

same_variants!(fn session_state(SessionLifecycleState) -> api::SessionState {
    Creating, Ready, Retiring, Quarantined,
});

same_variants!(fn session_health(SessionHealth) -> api::SessionHealth {
    Healthy, Degraded, Failed, Unknown,
});

same_variants!(fn claim_kind(SessionClaimKind) -> api::SessionClaimKind {
    RunnerMaintenance, InteractiveInput, ScenarioRun,
});

fn owner(source: &SessionOwnerSnapshot) -> api::SessionOwner {
    api::SessionOwner {
        owner_id: source.owner_id.clone(),
        client_kind: client_kind(source.client_kind),
        client_instance_id: source.client_instance_id.clone(),
        operation: source.operation.clone(),
        correlation_id: source.correlation_id.clone(),
        acquired_monotonic_nanoseconds: clamped(source.acquired_monotonic_nanoseconds),
        client_name: source.client_name.clone(),
    }
}

fn claim(source: &SessionClaimSnapshot) -> api::SessionClaim {
    api::SessionClaim {
        claim_id: source.claim_id.clone(),
        kind: claim_kind(source.kind),
        owner_id: source.owner_id.clone(),
    }
}

/// The kind a client says it is. `daemon` is the daemon's own and never accepted from a client.
///
/// `through_remote` is true for a request that arrived at Trail Remote's listener: the daemon
/// names that client itself, whatever it claims.
pub fn session_client_kind(
    source: api::ClientKind,
    through_remote: bool,
) -> TrailResult<SessionClientKind> {
    if through_remote {
        return Ok(SessionClientKind::Remote);
    }
    Ok(match source {
        api::ClientKind::Cli => SessionClientKind::Cli,
        api::ClientKind::Desktop => SessionClientKind::Desktop,
        api::ClientKind::Mcp => SessionClientKind::Mcp,
        api::ClientKind::Remote => SessionClientKind::Remote,
        api::ClientKind::Test => SessionClientKind::Test,
        api::ClientKind::Unknown => SessionClientKind::Unknown,
        api::ClientKind::Daemon => {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The daemon client kind is reserved for the daemon's own work.",
            )
            .detail("field", "clientKind"));
        }
    })
}

same_variants!(pub fn release_reason(SessionHoldReleaseReason) -> api::SessionReleasedEventReason {
    ClientRequest, Disconnected, Cancelled, DaemonShutdown, Invalidated,
});

pub fn shutdown(
    daemon_boot_id: &str,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ShutdownResponse {
    api::ShutdownResponse {
        accepted: true,
        daemon_boot_id: daemon_boot_id.to_owned(),
        metadata: metadata(correlation_id, version),
    }
}
