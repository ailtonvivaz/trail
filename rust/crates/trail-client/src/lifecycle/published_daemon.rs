//! Replacing a daemon that predates `POST /v0/daemon/retire`.
//!
//! Such a daemon cannot decide by itself whether it is idle, so the client reads what it is doing and stops it
//! only when nothing is. Work that starts between the reading and the stop can still be interrupted; a
//! reading that fails never counts as idle.

use trail_api::{ClientKind, PlatformSetupResponse, ProtocolVersion, SessionListResponse, SessionSnapshot};

use crate::{DaemonWire, TrailClientError, TrailClientErrorCode, TrailClientResult};

/// The first protocol whose daemon retires itself when idle.
const FIRST_WITH_RETIREMENT: ProtocolVersion = ProtocolVersion { major: 0, minor: 7 };

/// The daemon's own passive readings. Its other owners stand for work: a device in use, a microphone.
const PASSIVE_READERS: [&str; 2] = ["traild-observations", "traild-crash-capture"];

pub(super) fn retires_itself(version: ProtocolVersion) -> bool {
    version >= FIRST_WITH_RETIREMENT
}

pub(super) async fn stop_if_idle(wire: &DaemonWire, boot_id: &str) -> TrailClientResult<()> {
    if !is_idle(&wire.list_sessions().await?, &wire.get_platform_setup().await?) {
        return Err(TrailClientError::new(
            TrailClientErrorCode::DaemonUnavailable,
            "The running Trail daemon is busy.",
        )
        .detail("reason", "daemon_busy"));
    }
    let response = wire.shutdown_daemon().await?;
    if !response.accepted || response.daemon_boot_id != boot_id {
        return Err(TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The registered daemon did not confirm its shutdown.",
        ));
    }
    Ok(())
}

/// A recording, a Scenario, a stream and a trip each hold a Session for the client that asked; a platform
/// download holds none.
fn is_idle(sessions: &SessionListResponse, setup: &PlatformSetupResponse) -> bool {
    let installing = setup.platforms.iter().filter_map(|entry| entry.job.as_ref()).any(|job| job.outcome.is_none());
    !installing && sessions.sessions.iter().all(is_unused)
}

fn is_unused(session: &SessionSnapshot) -> bool {
    session.claims.is_empty()
        && session.owners.iter().all(|owner| {
            owner.client_kind == ClientKind::Daemon && PASSIVE_READERS.contains(&owner.client_instance_id.as_str())
        })
}
