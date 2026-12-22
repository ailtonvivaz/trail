//! What a slot answers about the device itself: its restart inside the Session and its screen
//! reader as the device list reads it.

use std::sync::PoisonError;

use trail_base::{TrailResult, capability_of};
use trail_device::{DeviceLockConnection, DeviceLockState, DeviceRestartInSessionConnection, DeviceRestartResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenReaderState, ScreenReaderStateConnection};

use super::{LeaseIdentity, Phase, RestartedBoot, SessionSlot};

static LIST_LOG: Logger = Logger::new(Area::Runtime, "session");

impl SessionSlot {
    /// Whether the ready Session's connection restarts its device inside the Session.
    pub(crate) fn can_restart_in_session(&self) -> bool {
        let state = self.lock();
        state.phase == Phase::Ready
            && state
                .ready
                .as_ref()
                .is_some_and(|context| capability_of::<dyn DeviceRestartInSessionConnection, _>(&context.connection).is_some())
    }

    /// Restarts the device inside the ready Session when its connection can (the generation and
    /// its leases live through the reboot); `None` when there is no ready Session or its platform
    /// restarts cold. Runtime-internal: the device transition fences new Sessions meanwhile.
    pub(crate) async fn restart_in_session(&self) -> TrailResult<Option<DeviceRestartResult>> {
        let (token, connection) = {
            let state = self.lock();
            if state.phase != Phase::Ready {
                return Ok(None);
            }
            let Some(context) = state.ready.as_ref() else { return Ok(None) };
            let Some(connection) = capability_of::<dyn DeviceRestartInSessionConnection, _>(&context.connection) else {
                return Ok(None);
            };
            (context.token.clone(), connection)
        };
        let result = connection.restart_in_session().await?;
        // The generation goes on over a new boot: whatever confirms the device by its boot (the
        // Android Tools before each operation) must expect this one, or it reads the restart as
        // another device and ends the Session the restart kept.
        if let Some(boot) = &result.device.boot_identity {
            let still_ready = self.lock().ready.as_ref().is_some_and(|context| context.token == token);
            if still_ready {
                *self.restarted_boot.lock().unwrap_or_else(PoisonError::into_inner) =
                    Some(RestartedBoot { session_id: token.session_id.clone(), boot_identity: boot.clone() });
            }
        }
        Ok(Some(result))
    }

    /// The device's lock state; `None` when its platform reports none.
    pub(crate) async fn device_lock_state(&self, lease: &LeaseIdentity) -> TrailResult<Option<DeviceLockState>> {
        let (token, connection) = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            (context.token.clone(), context.connection.clone())
        };
        let Some(lock) = capability_of::<dyn DeviceLockConnection, _>(&connection) else { return Ok(None) };
        let lock_state = lock.device_lock_state().await;
        self.validate_completed_output(lease, &token)?;
        Ok(Some(lock_state))
    }

    /// The reader of a ready Session, read without a lease for the device list: `None` when no
    /// Session is ready, the platform has no reader, or the read failed (logged).
    pub(crate) async fn observed_screen_reader_state(&self) -> Option<ScreenReaderState> {
        let reader = {
            let state = self.lock();
            if state.phase != Phase::Ready {
                return None;
            }
            capability_of::<dyn ScreenReaderStateConnection, _>(&state.ready.as_ref()?.connection)?
        };
        match reader.screen_reader_state().await {
            Ok(state) => state,
            Err(error) => {
                LIST_LOG.debug(
                    "screen_reader_list_read_failed",
                    &[("device", LogValue::id(&self.device_id)), ("error", LogValue::error(&error))],
                );
                None
            }
        }
    }
}
