//! The change signals a ready connection offers, borrowed under a lease: an observer re-reads on
//! a platform signal instead of on a blind timer.

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceFoldChangeObserving, DeviceLocationChangeObserving,
    DeviceLockChangeObserving, DeviceRotationLockChangeObserving, DeviceScreenReaderSpeechChangeObserving,
    RegionalSettingsChangeObserving, RuntimePermissionChangeObserving, ScreenContentChangeObserving,
    ScreenGeometryChangeObserving, SystemSettingsChangeObserving,
};
use trail_runtime::DeviceSessionConnection;

use super::device::fold_unavailable_error;
use super::{LeaseIdentity, SessionSlot};

type SignalOpening = Pin<Box<dyn Future<Output = TrailResult<EventStream<()>>> + Send>>;

impl SessionSlot {
    /// The connection's fold change signal (see `DeviceFoldChangeObserving`), borrowed under the
    /// caller's lease: the caller keeps that lease while it consumes the stream, which ends with
    /// the generation. A connection that does not signal fails `capability_unavailable`.
    pub(crate) async fn observe_fold_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        let (token, fold) = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            let Some(fold) = capability_of::<dyn DeviceFoldChangeObserving, _>(&context.connection) else {
                return Err(fold_unavailable_error());
            };
            (context.token.clone(), fold)
        };
        // Host-side, like the fold read: a failure never retires the Session.
        let changes = fold.fold_changes().await?;
        self.validate_completed_output(lease, &token)?;
        Ok(changes)
    }

    /// The connection's screen content change signal (see `ScreenContentChangeObserving`),
    /// borrowed under the caller's lease like `observe_fold_changes`.
    pub(crate) async fn observe_screen_content_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal screen content changes.", |connection| {
            let observing = capability_of::<dyn ScreenContentChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.screen_content_changes().await }))
        })
        .await
    }

    /// The connection's device lock change signal (see `DeviceLockChangeObserving`), borrowed
    /// under the caller's lease like `observe_fold_changes`.
    pub(crate) async fn observe_device_lock_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal lock changes.", |connection| {
            let observing = capability_of::<dyn DeviceLockChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.device_lock_changes().await }))
        })
        .await
    }

    /// The connection's screen geometry change signal (see `ScreenGeometryChangeObserving`),
    /// borrowed under the caller's lease like `observe_fold_changes`.
    pub(crate) async fn observe_screen_geometry_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal screen geometry changes.", |connection| {
            let observing = capability_of::<dyn ScreenGeometryChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.screen_geometry_changes().await }))
        })
        .await
    }

    /// The connection's runtime permission change signal (see `RuntimePermissionChangeObserving`),
    /// borrowed under the caller's lease like `observe_fold_changes`.
    pub(crate) async fn observe_runtime_permission_changes(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal permission changes.", |connection| {
            let observing = capability_of::<dyn RuntimePermissionChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.runtime_permission_changes().await }))
        })
        .await
    }

    /// The connection's application inventory change signal (see
    /// `ApplicationInventoryChangeObserving`), borrowed under the caller's lease.
    pub(crate) async fn observe_application_inventory_changes(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal application changes.", |connection| {
            let observing = capability_of::<dyn ApplicationInventoryChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.application_inventory_changes().await }))
        })
        .await
    }

    /// The connection's regional settings change signal (see `RegionalSettingsChangeObserving`),
    /// borrowed under the caller's lease.
    pub(crate) async fn observe_regional_settings_changes(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal regional changes.", |connection| {
            let observing = capability_of::<dyn RegionalSettingsChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.regional_settings_changes().await }))
        })
        .await
    }

    /// The connection's accessibility, display and screen reader settings change signal (see
    /// `SystemSettingsChangeObserving`), borrowed under the caller's lease.
    pub(crate) async fn observe_system_settings_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal settings changes.", |connection| {
            let observing = capability_of::<dyn SystemSettingsChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.system_settings_changes().await }))
        })
        .await
    }

    /// The connection's location fix change signal (see `DeviceLocationChangeObserving`),
    /// borrowed under the caller's lease.
    pub(crate) async fn observe_device_location_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal location changes.", |connection| {
            let observing = capability_of::<dyn DeviceLocationChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.device_location_changes().await }))
        })
        .await
    }

    /// The connection's screen reader speech signal (see
    /// `DeviceScreenReaderSpeechChangeObserving`), borrowed under the caller's lease.
    pub(crate) async fn observe_screen_reader_speech_changes(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal screen reader speech.", |connection| {
            let observing = capability_of::<dyn DeviceScreenReaderSpeechChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.screen_reader_speech_changes().await }))
        })
        .await
    }

    /// The connection's rotation lock change signal (see `DeviceRotationLockChangeObserving`),
    /// borrowed under the caller's lease like `observe_fold_changes`.
    pub(crate) async fn observe_rotation_lock_changes(&self, lease: &LeaseIdentity) -> TrailResult<EventStream<()>> {
        self.observe_connection_signal(lease, "This device does not signal rotation lock changes.", |connection| {
            let observing = capability_of::<dyn DeviceRotationLockChangeObserving, _>(connection)?;
            Some(Box::pin(async move { observing.rotation_lock_changes().await }))
        })
        .await
    }

    /// A change signal the ready connection opens (`open` answers `None` when it has none: then
    /// `capability_unavailable`). A failure never retires the Session: the observer falls back
    /// to its interval.
    async fn observe_connection_signal(
        &self,
        lease: &LeaseIdentity,
        unavailable: &'static str,
        open: impl FnOnce(&Arc<dyn DeviceSessionConnection>) -> Option<SignalOpening>,
    ) -> TrailResult<EventStream<()>> {
        let (token, opening) = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            (context.token.clone(), open(&context.connection))
        };
        let Some(opening) = opening else {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, unavailable));
        };
        let changes = opening.await?;
        self.validate_completed_output(lease, &token)?;
        Ok(changes)
    }
}
