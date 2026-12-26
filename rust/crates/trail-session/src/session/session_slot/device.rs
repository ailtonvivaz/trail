//! What a slot answers about the device itself and the changes it makes to it: its restart inside
//! the Session, its lock, its protected screen, its fold and turn, its rotation lock, and its
//! screen reader as the device list reads it.

use std::sync::{Arc, PoisonError};

use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, RuntimeClock, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldConnection, DeviceFoldDrive, DeviceFoldObservation, DeviceFoldReceipt,
    DeviceFoldState, DeviceLockConnection, DeviceLockState, DeviceOrientationConnection,
    DeviceRestartInSessionConnection, DeviceRestartResult, DeviceRotationLockConnection, DeviceRotationLockObservation,
    HeldOrientation, ProtectedScreenConnection, ProtectedScreenObservation,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    DevicePhysicalOrientation, DeviceSessionConnection, GenerationToken, ScreenReaderState,
    ScreenReaderStateConnection, SessionMutationReceipt,
};

use super::mutations::SessionMutationValue;
use super::{LeaseIdentity, Phase, RestartedBoot, SessionSlot, cancellation_error, duration};

static LIST_LOG: Logger = Logger::new(Area::Runtime, "session");
static FOLD_LOG: Logger = Logger::new(Area::Runtime, "fold");

/// Reads left after a fold change times out waiting for its panel, and the time between them.
const FOLD_LATE_ARRIVAL_READS: u32 = 3;
const FOLD_LATE_ARRIVAL_INTERVAL_NANOSECONDS: u64 = 700_000_000;

/// The capability error of a device without a fold.
pub(super) fn fold_unavailable_error() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This Session's device has no hinge to read or move.")
        .detail("capability", "fold")
}

fn rotation_lock_unavailable_error() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "This device has no rotation lock of its own; turn it with the device orientation.",
    )
    .detail("capability", "rotationLock")
}

impl SessionSlot {
    /// Whether the ready Session's connection restarts its device inside the Session.
    pub(crate) fn can_restart_in_session(&self) -> bool {
        let state = self.lock();
        state.phase == Phase::Ready
            && state.ready.as_ref().is_some_and(|context| {
                capability_of::<dyn DeviceRestartInSessionConnection, _>(&context.connection).is_some()
            })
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

    /// The ready connection under `lease`, with the generation it belongs to.
    fn lease_connection(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<(GenerationToken, Arc<dyn DeviceSessionConnection>)> {
        let state = self.lock();
        let (context, _) = self.ready_lease(&state, lease)?;
        Ok((context.token.clone(), context.connection.clone()))
    }

    /// The protected screen the guest shows now (read on the host, never retires the Session). A
    /// platform without protected screens answers `None`: its capture shows everything.
    pub(crate) async fn protected_screen(&self, lease: &LeaseIdentity) -> TrailResult<ProtectedScreenObservation> {
        let (token, connection) = self.lease_connection(lease)?;
        let (protected_screen, capture_shows_protected_screens) =
            match capability_of::<dyn ProtectedScreenConnection, _>(&connection) {
                Some(protected) => {
                    let capture_shows = protected.capture_shows_protected_screens();
                    // Read over the host substrate: a failed read says nothing about the Runner,
                    // so it never retires the Session.
                    (protected.protected_screen().await?, capture_shows)
                }
                None => (None, true),
            };
        self.validate_completed_output(lease, &token)?;
        Ok(ProtectedScreenObservation {
            device_id: self.device_id.clone(),
            session_id: token.session_id.clone(),
            generation: token.ordinal,
            protected_screen,
            capture_shows_protected_screens,
        })
    }

    /// The fold of a multi-panel device; `capability_unavailable` on a single-panel one.
    pub(crate) async fn fold_state(&self, lease: &LeaseIdentity) -> TrailResult<DeviceFoldObservation> {
        let (token, connection) = self.lease_connection(lease)?;
        let fold = capability_of::<dyn DeviceFoldConnection, _>(&connection).ok_or_else(fold_unavailable_error)?;
        // The fold is read on the host, without the Runner: a failed read says nothing about the
        // Runner, so it never retires the Session.
        let state = fold.fold_state().await?;
        self.validate_completed_output(lease, &token)?;
        Ok(DeviceFoldObservation {
            device_id: self.device_id.clone(),
            session_id: token.session_id.clone(),
            generation: token.ordinal,
            state,
        })
    }

    /// Turns the device, ordered with every other mutation but returning as soon as the platform
    /// took the turn: the guest redraws after it, which the screen stream and geometry report.
    pub(crate) async fn set_device_orientation(
        &self,
        orientation: DevicePhysicalOrientation,
        lease: &LeaseIdentity,
    ) -> TrailResult<SessionMutationReceipt> {
        let orientation = orientation.validated_held()?;
        let (_, connection) = self.lease_connection(lease)?;
        let Some(turning) = capability_of::<dyn DeviceOrientationConnection, _>(&connection) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Session's device cannot be turned.",
            )
            .detail("capability", "orientation"));
        };
        self.perform_ordered_mutation(lease, "device.orientation.set", true, move || async move {
            turning.set_device_orientation(orientation).await
        })
        .await
    }

    /// The device's rotation lock, read on the host (never retires the Session).
    pub(crate) async fn rotation_lock(&self, lease: &LeaseIdentity) -> TrailResult<DeviceRotationLockObservation> {
        let (token, connection) = self.lease_connection(lease)?;
        let locking = capability_of::<dyn DeviceRotationLockConnection, _>(&connection)
            .ok_or_else(rotation_lock_unavailable_error)?;
        let state = locking.rotation_lock().await?;
        self.validate_completed_output(lease, &token)?;
        Ok(DeviceRotationLockObservation {
            device_id: self.device_id.clone(),
            session_id: token.session_id.clone(),
            generation: token.ordinal,
            state,
        })
    }

    /// Turns the rotation automatic or locks it, ordered with every other mutation.
    pub(crate) async fn set_rotation_automatic(
        &self,
        automatic: bool,
        lease: &LeaseIdentity,
    ) -> TrailResult<SessionMutationReceipt> {
        let (_, connection) = self.lease_connection(lease)?;
        let locking = capability_of::<dyn DeviceRotationLockConnection, _>(&connection)
            .ok_or_else(rotation_lock_unavailable_error)?;
        self.perform_ordered_mutation(lease, "device.rotation-lock.set", true, move || async move {
            locking.set_rotation_automatic(automatic).await
        })
        .await
    }

    /// Continuous fold drive (the hinge), ordered with every other mutation but returning as soon
    /// as the platform accepted the value: the lit panel may change after it, which the screen
    /// stream and geometry observers report.
    pub(crate) async fn drive_fold(
        &self,
        drive: DeviceFoldDrive,
        lease: &LeaseIdentity,
    ) -> TrailResult<SessionMutationReceipt> {
        let drive = drive.validated()?;
        let (_, connection) = self.lease_connection(lease)?;
        let fold = capability_of::<dyn DeviceFoldConnection, _>(&connection).ok_or_else(fold_unavailable_error)?;
        self.perform_ordered_mutation(
            lease,
            "device.fold.drive",
            true,
            move || async move { fold.drive_fold(drive).await },
        )
        .await
    }

    /// Explicit fold change (posture, pose or angle), ordered with every other mutation. A posture
    /// change lights another panel, so geometry and semantic fingerprints taken before it no
    /// longer describe the screen; the mutation sequence makes observations in flight stale.
    pub(crate) async fn change_fold(
        &self,
        request: DeviceFoldChangeRequest,
        lease: &LeaseIdentity,
    ) -> TrailResult<DeviceFoldReceipt> {
        let (_, connection) = self.lease_connection(lease)?;
        let fold = capability_of::<dyn DeviceFoldConnection, _>(&connection).ok_or_else(fold_unavailable_error)?;
        let clock = self.clock.clone();
        let device_id = self.device_id.clone();
        let completion = self
            .enqueue_mutation(lease, "device.fold", false, false, move |context| async move {
                let before = fold.fold_state().await?;
                let after = change_fold_allowing_a_late_panel(
                    request,
                    fold.as_ref(),
                    clock.as_ref(),
                    &device_id,
                    &context.cancelled,
                )
                .await?;
                Ok(SessionMutationValue::FoldChange { before, after })
            })
            .await?;
        let SessionMutationValue::FoldChange { before, after } = completion.value else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The fold change completed without a fold result."));
        };
        if let Some(expected) = request.target.expected_posture()
            && after.posture != expected
        {
            // The connection fails `timeout` when the panel does not light; a different panel here
            // is a connection that broke its contract.
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The fold change completed on a panel other than the one it waited for.",
            )
            .detail("expectedPosture", expected.as_str())
            .detail("posture", after.posture.as_str()));
        }
        Ok(DeviceFoldReceipt {
            device_id: self.device_id.clone(),
            session_id: completion.receipt.session_id,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            before,
            after,
            duration_nanoseconds: duration(completion.started_at, completion.finished_at),
        })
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

/// The guest can light the panel a moment after the connection's wait gives up: a timed-out change
/// whose panel lights within a few reads is no failure. Every client (CLI, MCP, the desktop) gets
/// the same grace.
async fn change_fold_allowing_a_late_panel(
    request: DeviceFoldChangeRequest,
    fold: &dyn DeviceFoldConnection,
    clock: &dyn RuntimeClock,
    device_id: &DeviceId,
    cancelled: &CancellationToken,
) -> TrailResult<DeviceFoldState> {
    let timed_out = match fold.change_fold(request).await {
        Err(error) if error.code == TrailErrorCode::Timeout => error,
        changed => return changed,
    };
    let Some(expected) = request.target.expected_posture() else { return Err(timed_out) };
    for attempt in 1..=FOLD_LATE_ARRIVAL_READS {
        let wake = clock.now().wrapping_add(FOLD_LATE_ARRIVAL_INTERVAL_NANOSECONDS);
        tokio::select! {
            biased;
            () = cancelled.cancelled() => return Err(cancellation_error()),
            () = clock.sleep_until(wake) => {}
        }
        let state = fold.fold_state().await?;
        if state.posture == expected {
            FOLD_LOG.debug(
                "Fold panel lit after the change timed out",
                &[
                    ("device", LogValue::id(device_id)),
                    ("posture", LogValue::public(expected.as_str())),
                    ("attempt", LogValue::public(attempt)),
                ],
            );
            return Ok(state);
        }
    }
    FOLD_LOG.debug(
        "Fold panel still unlit after the late reads",
        &[("device", LogValue::id(device_id)), ("posture", LogValue::public(expected.as_str()))],
    );
    Err(timed_out)
}
