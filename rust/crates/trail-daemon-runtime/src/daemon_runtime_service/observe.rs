//! The change signals a client may follow, each under a Session lease of its own.

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_runtime::SessionOwnerRequest;

use super::DaemonRuntimeService;

impl DaemonRuntimeService {
    /// The device's rotation lock change signal: the lease `owner` opens lives as long as the
    /// stream.
    pub async fn observe_device_rotation_lock_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_rotation_lock_changes().await },
        )
        .await
    }

    /// The device's own location fix change signal; the lease ends with the stream.
    pub async fn observe_device_location_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_device_location_changes().await },
        )
        .await
    }

    /// The device's fold change signal. The lease `owner` opens here lives as long as the stream
    /// (the signal borrows it); dropping the stream stops the connection's source and then releases
    /// the lease.
    pub async fn observe_fold_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move { access.observe_fold_changes().await }).await
    }

    /// The device's screen content change signal, like `observe_fold_changes`.
    pub async fn observe_screen_content_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_screen_content_changes().await },
        )
        .await
    }

    /// The device's lock change signal, like `observe_fold_changes`.
    pub async fn observe_device_lock_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_device_lock_changes().await },
        )
        .await
    }

    /// The device's screen geometry change signal (a turn, a fold, a resize), like
    /// `observe_fold_changes`.
    pub async fn observe_screen_geometry_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_screen_geometry_changes().await },
        )
        .await
    }

    /// The device's application inventory change signal (installs, updates, removals).
    pub async fn observe_application_inventory_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move {
            access.observe_application_inventory_changes().await
        })
        .await
    }

    /// The device's regional change signal (Settings, a shell), for the `regional` topic.
    pub async fn observe_regional_settings_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move {
            access.observe_regional_settings_changes().await
        })
        .await
    }

    /// The device's accessibility, display and screen reader settings change signal (Android Runner
    /// push), for the `accessibilitySettings` and `screenReader` topics.
    pub async fn observe_system_settings_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(
            device_id,
            owner,
            |access| async move { access.observe_system_settings_changes().await },
        )
        .await
    }
}
