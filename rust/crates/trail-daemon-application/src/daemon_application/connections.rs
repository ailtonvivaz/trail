//! Connections that keep a device's Session: holds and log follows.

use std::sync::Arc;

use futures_util::FutureExt;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{CloseObserver, LogFollowController, SessionHoldController, SessionHoldReleaseReason};
use trail_diagnostics::LogFollowRequest;
use trail_runtime::SessionOwnerRequest;

use super::DaemonApplication;
use crate::DeviceOccupants;

pub(super) fn stopped_admission(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, message).retryable(true)
}

pub(super) fn require_connection_id(connection_id: &str, empty_message: &str) -> TrailResult<()> {
    if connection_id.is_empty() {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, empty_message));
    }
    Ok(())
}

/// Gives a connection's place back when its owner closes.
pub(super) fn vacate(occupants: &DeviceOccupants) -> CloseObserver {
    let occupants = occupants.clone();
    Arc::new(move |connection_id: String| {
        let occupants = occupants.clone();
        async move { occupants.remove(&connection_id) }.boxed()
    })
}

impl DaemonApplication {
    pub fn occupants(&self) -> &DeviceOccupants {
        &self.occupants
    }

    pub async fn open_session_hold(
        &self,
        connection_id: &str,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Arc<SessionHoldController>> {
        let _work = self.admit_work()?;
        require_connection_id(connection_id, "Session hold connection ID must not be empty.")?;
        let place = self.occupants.reserve(connection_id, "A Session hold is already bound to this connection.")?;
        let opened = self.runtime.open_session(device_id, owner).await?;
        let hold = Arc::new(SessionHoldController::new(connection_id, opened, vacate(&self.occupants)));
        if let Err(_place) = place.bind(hold.clone()) {
            hold.close(SessionHoldReleaseReason::DaemonShutdown).await;
            return Err(stopped_admission("The daemon stopped admission while opening the Session hold."));
        }
        Ok(hold)
    }

    pub async fn open_log_follow(
        &self,
        connection_id: &str,
        device_id: &DeviceId,
        request: LogFollowRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Arc<LogFollowController>> {
        let _work = self.admit_work()?;
        require_connection_id(connection_id, "Log follow connection ID must not be empty.")?;
        let place =
            self.occupants.reserve(connection_id, "A daemon connection is already bound to this identifier.")?;
        let opened = self.runtime.open_log_follow(device_id, request, owner).await?;
        let follow = Arc::new(LogFollowController::new(connection_id, opened, vacate(&self.occupants)));
        if let Err(_place) = place.bind(follow.clone()) {
            follow.close(SessionHoldReleaseReason::DaemonShutdown).await;
            return Err(stopped_admission("The daemon stopped admission while opening log follow."));
        }
        Ok(follow)
    }
}
