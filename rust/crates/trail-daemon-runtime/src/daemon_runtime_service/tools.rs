//! The device's tools: permissions, clipboard, biometrics, language and region, location, app data,
//! performance and the network proxy.

use std::time::Duration;

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_diagnostics::{
    AppDataContentResult, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest,
    AppDataSourceListResult, AppDataTableResult, PerformanceSample, PerformanceSampleRequest,
};
use trail_location::{
    LocationAppliedProvenance, LocationCoordinates, LocationMutationResult, LocationPlace, LocationReadbackResult,
};
use trail_network::{
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationResult, NetworkProxyProbeRequest,
    NetworkProxyProbeResult,
};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;
use trail_tools::{
    AppPermissionsResult, BiometricEnrollmentResult, BiometricMatchOutcome, BiometricMatchResult,
    BiometricPromptResult, ClipboardReadResult, ClipboardWriteResult, PermissionKind, PermissionMutationResult,
    PermissionStatus, RegionalChanges, RegionalMutationResult, RegionalPreviewResult, RegionalSettingsResult,
    ToolCapabilityReport,
};

use super::DaemonRuntimeService;

impl DaemonRuntimeService {
    pub async fn tool_capabilities(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ToolCapabilityReport> {
        self.read(device_id, owner, |access| async move { self.toolbox.capabilities(&access).await }).await
    }

    pub async fn sample_performance(
        &self,
        device_id: &DeviceId,
        request: &PerformanceSampleRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PerformanceSample> {
        self.change(device_id, owner, |access| async move { self.toolbox.sample_performance(request, &access).await })
            .await
    }

    pub async fn list_app_permissions(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppPermissionsResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.list_permissions(bundle_id, &access).await })
            .await
    }

    pub async fn set_app_permission(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PermissionMutationResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.set_permission(bundle_id, kind, status, &access).await
        })
        .await
    }

    pub async fn reset_app_permissions(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PermissionMutationResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.reset_permissions(bundle_id, &access).await })
            .await
    }

    /// The safety interval of the device's permissions observation (no Session, no device I/O).
    pub fn permissions_safety_interval(&self, device_id: &DeviceId) -> Duration {
        self.toolbox.permissions_safety_interval(device_id)
    }

    /// The provider's permission change signal for one application. The lease `owner` opens here
    /// lives as long as the stream: the Android signal borrows it. Dropping the stream stops the
    /// provider's source and then releases the lease.
    pub async fn observe_permission_changes(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move {
            self.toolbox.observe_permission_changes(bundle_id, &access).await
        })
        .await
    }

    pub async fn read_clipboard(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ClipboardReadResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.read_clipboard(&access).await }).await
    }

    pub async fn write_clipboard(
        &self,
        device_id: &DeviceId,
        text: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ClipboardWriteResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.write_clipboard(text, &access).await }).await
    }

    /// The platform's biometric enrollment change signal for the device (no Session: it watches host
    /// state). `capability_unavailable` when the platform has none.
    pub async fn biometric_enrollment_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        self.toolbox.biometric_enrollment_changes(device_id).await
    }

    pub async fn detect_biometric_prompt(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricPromptResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.detect_biometric_prompt(&access).await }).await
    }

    pub async fn get_biometric_enrollment(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricEnrollmentResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.biometric_enrollment(&access).await }).await
    }

    pub async fn set_biometric_enrollment(
        &self,
        device_id: &DeviceId,
        enrolled: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricEnrollmentResult> {
        self.change(
            device_id,
            owner,
            |access| async move { self.toolbox.set_biometric_enrollment(enrolled, &access).await },
        )
        .await
    }

    pub async fn respond_to_biometric_prompt(
        &self,
        device_id: &DeviceId,
        outcome: BiometricMatchOutcome,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricMatchResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.respond_to_biometric_prompt(outcome, &access).await
        })
        .await
    }

    pub async fn regional_settings(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalSettingsResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.regional_settings(&access).await }).await
    }

    pub async fn preview_regional_changes(
        &self,
        device_id: &DeviceId,
        changes: &RegionalChanges,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalPreviewResult> {
        self.read(
            device_id,
            owner,
            |access| async move { self.toolbox.preview_regional_changes(changes, &access).await },
        )
        .await
    }

    pub async fn apply_regional_changes(
        &self,
        device_id: &DeviceId,
        changes: &RegionalChanges,
        relaunch_arguments: &[String],
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalMutationResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.apply_regional_changes(changes, relaunch_arguments.to_vec(), &access).await
        })
        .await
    }

    pub async fn set_location(
        &self,
        device_id: &DeviceId,
        coordinates: LocationCoordinates,
        place: Option<&LocationPlace>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.set_location(coordinates, place.cloned(), LocationAppliedProvenance::Direct, &access).await
        })
        .await
    }

    /// The same change on a Session somebody already holds: a trip moves the device many times.
    pub async fn set_location_using(
        &self,
        access: &DeviceSessionAccess,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        provenance: LocationAppliedProvenance,
    ) -> TrailResult<()> {
        self.toolbox.set_location(coordinates, place, provenance, access).await.map(|_| ())
    }

    /// Persists the position a trip last applied (see `TrailToolbox::persist_applied_location`).
    pub fn persist_applied_location(&self, access: &DeviceSessionAccess) {
        self.toolbox.persist_applied_location(access);
    }

    pub async fn clear_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.clear_location(&access).await }).await
    }

    pub async fn current_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationReadbackResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.current_location(&access).await }).await
    }

    pub async fn list_app_data_sources(
        &self,
        device_id: &DeviceId,
        request: &AppDataListSourcesRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataSourceListResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.list_app_data_sources(request, &access).await })
            .await
    }

    pub async fn read_app_data_content(
        &self,
        device_id: &DeviceId,
        request: &AppDataReadContentRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataContentResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.read_app_data_content(request, &access).await })
            .await
    }

    pub async fn read_app_data_table(
        &self,
        device_id: &DeviceId,
        request: &AppDataReadTableRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataTableResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.read_app_data_table(request, &access).await })
            .await
    }

    /// The provider's App Data change signal for one application (iOS Simulator: its data container,
    /// by FSEvents). The lease `owner` opens lives as long as the stream.
    pub async fn observe_app_data_changes(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        source_id: Option<&str>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move {
            self.toolbox.observe_app_data_changes(application_id, source_id, &access).await
        })
        .await
    }

    pub async fn inspect_http_using(
        &self,
        access: &DeviceSessionAccess,
        application_id: &str,
    ) -> TrailResult<std::sync::Arc<dyn trail_network::DebugTraffic>> {
        self.toolbox.inspect_http(access, application_id).await
    }

    pub async fn configure_network_proxy(
        &self,
        device_id: &DeviceId,
        request: &NetworkProxyConfiguration,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyConfigurationResult> {
        self.change(
            device_id,
            owner,
            |access| async move { self.toolbox.configure_network_proxy(request, &access).await },
        )
        .await
    }

    pub async fn debug_traffic_using(
        &self,
        access: &DeviceSessionAccess,
        app: &str,
        offer: trail_network::NetworkProxyEventOffer,
    ) -> TrailResult<trail_tools::DebugTrafficReader> {
        self.toolbox.debug_traffic(app, offer, access).await
    }

    /// Open the app’s traffic reader on the session that owns the selected target.
    pub async fn read_app_traffic_using(
        &self,
        access: &DeviceSessionAccess,
        application_id: &str,
        sink: trail_tools::AppTrafficSink,
    ) -> TrailResult<trail_tools::AppTrafficReader> {
        self.toolbox.read_app_traffic(application_id, sink, access).await
    }

    /// True when the device dropped its connections: `access` is gone and a new Session is needed.
    pub async fn prepare_network_proxy_using(&self, access: &DeviceSessionAccess) -> TrailResult<bool> {
        self.toolbox.prepare_network_proxy(access).await
    }

    pub async fn configure_network_proxy_using(
        &self,
        access: &DeviceSessionAccess,
        request: &NetworkProxyConfiguration,
    ) -> TrailResult<NetworkProxyConfigurationResult> {
        self.toolbox.configure_network_proxy(request, access).await
    }

    pub async fn clear_network_proxy(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyClearResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.clear_network_proxy(&access).await }).await
    }

    pub async fn clear_network_proxy_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<NetworkProxyClearResult> {
        self.toolbox.clear_network_proxy(access).await
    }

    pub async fn probe_network_proxy(
        &self,
        device_id: &DeviceId,
        request: &NetworkProxyProbeRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyProbeResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.probe_network_proxy(request, &access).await })
            .await
    }

    pub async fn probe_network_proxy_using(
        &self,
        access: &DeviceSessionAccess,
        request: &NetworkProxyProbeRequest,
    ) -> TrailResult<NetworkProxyProbeResult> {
        self.toolbox.probe_network_proxy(request, access).await
    }
}
