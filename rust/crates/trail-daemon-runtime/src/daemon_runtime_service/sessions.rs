//! Opening, probing and listing Sessions.

use std::collections::HashMap;
use std::future::Future;

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::OpenedSession;
use trail_device::DeviceLockState;
use trail_runtime::{
    ScreenReaderState, SessionClientKindRunner, SessionOperationKind, SessionOwnerRequest, SessionSnapshot,
};
use trail_session::{DeviceSessionAccess, SessionGenerationEvent};
use trail_wire::DaemonSessionProbeResult;

use super::DaemonRuntimeService;
use crate::{DaemonDeviceObservationSubscription, DaemonSessionObservationSubscription};

impl DaemonRuntimeService {
    /// One finite operation that may change the device, on its Session.
    pub(super) async fn change<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        operation: F,
    ) -> TrailResult<T>
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        self.runtime.with_session(device_id, owner, SessionOperationKind::Change, operation).await
    }

    /// One finite operation that only reads the device or waits on it: it runs once more when the
    /// Session's Runner was lost under it.
    pub(super) async fn read<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        operation: F,
    ) -> TrailResult<T>
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        self.runtime.with_session(device_id, owner, SessionOperationKind::Read, operation).await
    }

    /// Reads the app's simulated recorder through its current Session.
    pub async fn instance_microphone(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<trail_tools::MicrophoneState> {
        self.read(device_id, owner, trail_instance::microphone::state).await
    }

    /// One finite microphone operation, on the device's Session.
    pub async fn with_microphone_session<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        operation: F,
    ) -> TrailResult<T>
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        self.change(device_id, owner, operation).await
    }

    pub fn open_session_observation(&self) -> DaemonSessionObservationSubscription {
        self.session_observation_source.open()
    }

    pub async fn open_device_observation(&self) -> DaemonDeviceObservationSubscription {
        self.device_observation_source.open().await
    }

    /// The Session generations of a device for a passive companion: creates and keeps no Session.
    pub fn session_generations(&self, device_id: &DeviceId) -> EventStream<SessionGenerationEvent> {
        self.runtime.session_generations(device_id)
    }

    pub fn session_snapshots(&self) -> Vec<SessionSnapshot> {
        self.runtime.session_snapshots()
    }

    pub async fn screen_reader_states(&self) -> HashMap<DeviceId, ScreenReaderState> {
        self.runtime.screen_reader_states().await
    }

    /// The snapshot of the Session `access` leases.
    fn snapshot_of(&self, access: &DeviceSessionAccess) -> TrailResult<SessionSnapshot> {
        let is_leased = |snapshot: &SessionSnapshot| {
            snapshot.device_id == *access.device_id()
                && snapshot.session_id == access.session_id()
                && snapshot.generation == access.generation()
        };
        self.runtime.session_snapshots().into_iter().find(is_leased).ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "The Runtime omitted an owned Session from its snapshot.")
                .detail("deviceId", access.device_id().as_str())
                .detail("sessionId", access.session_id())
        })
    }

    pub async fn probe_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonSessionProbeResult> {
        // An owner that drives the Runner (CLI, MCP) gets the full functional round-trip; the
        // Desktop only needs the host substrate and never waits for a Runner.
        let drives_runner = owner.client_kind.drives_runner();
        self.change(device_id, owner, |access| async move {
            let ping = if drives_runner { access.ping().await? } else { access.confirm_lease_readiness().await? };
            let device_lock: Option<DeviceLockState> = access.device_lock_state().await?;
            Ok(DaemonSessionProbeResult { session: self.snapshot_of(&access)?, ping, released: true, device_lock })
        })
        .await
    }

    /// A Session held until its handle closes.
    pub async fn open_session(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<OpenedSession> {
        let handle = self.runtime.open_session(device_id, owner).await?;
        // A handle dropped on the way out gives its lease back.
        let snapshot = self.snapshot_of(handle.access())?;
        Ok(OpenedSession { handle, snapshot })
    }

    pub fn selected_application_id(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> Option<String> {
        self.runtime.selected_application_id(device_id, owner)
    }
}
