//! The environment of a real process: the daemon through [`TrailClient`], and the process, the
//! terminal and the files of this machine.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use trail_api as api;
use trail_client::installation::{Notice, TrailCommandLink, TrailProductVersion};
use trail_client::stream::ScreenStream;
use trail_client::{
    DaemonStatus, RunningDaemon, ScreenGate, TrailActionBatchStep, TrailClient, TrailClientConfiguration,
    TrailClientError, TrailClientErrorCode, TrailClientResult, TrailDesktopLink, TrailObservationTopic, TrailObserved,
    TrailObservedReading,
};
use trail_client::{LogFollowCloser, NetworkEventStreamCloser, SessionHoldReleaser};
use trail_client_models::*;
use trail_logging::{Area, LogValue, Logger};
use trail_support_export::{
    DEFAULT_FEED_TIMEOUT, SystemRelease, TrailUpdateFeedError, TrailUpdateRequestToken, feed_url, fetch_feed,
    update_status,
};
use uuid::Uuid;

use super::*;
// Named here because the models have types of the same name.
use super::{MicrophoneDriverAction, NetworkBodyDirection};

static LOG: Logger = Logger::new(Area::Cli, "process");

/// The real machine and the local daemon. Nothing is read or started until a command asks.
#[derive(Clone)]
pub struct LiveEnvironment {
    client: TrailClient,
}

impl LiveEnvironment {
    pub fn new(client: TrailClient) -> Self {
        Self { client }
    }

    /// The command line of this process: its data folder, and who runs it.
    pub fn current_cli() -> Self {
        let variable = |name: &str| std::env::var(name).ok();
        let home = trail_host::paths::user_home().unwrap_or_default();
        let configuration = TrailClientConfiguration::development_default(&variable, &home);
        let identity = trail_client::ClientIdentityDetector::current_cli(&variable);
        let client = TrailClient::new(configuration, identity.kind, identity.instance_id);
        client.set_client_name(identity.name.as_deref());
        Self::new(client)
    }
}

/// A wire value as the models name it.
fn known<T>(value: Option<T>) -> TrailClientResult<T> {
    value.ok_or_else(|| TrailClientError::new(TrailClientErrorCode::InvalidArgument, "This value is not supported."))
}

struct HeldScreenStream(Arc<ScreenStream>);

#[async_trait]
impl StreamClose for HeldScreenStream {
    async fn close(&self) -> TrailClientResult<()> {
        self.0.close().await
    }
}

#[async_trait]
impl StreamClose for LogFollowCloser {
    async fn close(&self) -> TrailClientResult<()> {
        LogFollowCloser::close(self).await
    }
}

#[async_trait]
impl StreamClose for NetworkEventStreamCloser {
    async fn close(&self) -> TrailClientResult<()> {
        NetworkEventStreamCloser::close(self).await
    }
}

#[async_trait]
impl StreamClose for SessionHoldReleaser {
    async fn close(&self) -> TrailClientResult<()> {
        self.release().await
    }
}

/// What a daemon operation answers, as the model the commands read.
fn modeled<W, M>(value: Option<W>) -> TrailClientResult<Option<M>>
where
    M: TryFrom<W>,
    M::Error: std::fmt::Display,
{
    value.map(M::try_from).transpose().map_err(|error| {
        LOG.debug("The daemon answer could not be read.", &[("error", LogValue::private(error.to_string()))]);
        TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon sent an invalid response.")
    })
}

#[async_trait]
impl DaemonEnvironment for LiveEnvironment {
    async fn daemon_status(&self) -> TrailClientResult<DaemonStatus> {
        Ok(self.client.daemon_status().await)
    }

    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        self.client.host_readiness().await
    }

    async fn daemon_health(&self) -> TrailClientResult<Option<DaemonHealth>> {
        modeled(self.client.daemon_health().await?)
    }

    async fn ensure_daemon(&self) -> TrailClientResult<RunningDaemon> {
        self.client.ensure_daemon().await
    }

    async fn shutdown_daemon(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        modeled(self.client.shutdown_daemon().await?)
    }

    async fn shutdown_daemon_and_devices(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        self.client.shutdown_daemon_and_devices(None).await
    }

    async fn instances(&self) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        self.client.instances().await
    }

    async fn instance(&self, device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        self.client.instance(device_id).await
    }

    async fn open_instance(
        &self,
        build: &str,
        options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        self.client.open_instance(build, options).await
    }

    async fn discard_instance(&self, device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        self.client.discard_instance(device_id).await
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.client.devices().await
    }

    async fn start_device(&self, device: &str, cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        self.client.start_device(device, cold_boot).await
    }

    async fn stop_device(&self, device: &str) -> TrailClientResult<DeviceStopReceipt> {
        self.client.stop_device(device).await
    }

    async fn restart_device(&self, device: &str) -> TrailClientResult<DeviceRestartReceipt> {
        self.client.restart_device(device).await
    }

    async fn take_over_device(&self, device: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        self.client.take_over_device(device).await
    }

    async fn device_control(&self, device: &str) -> TrailClientResult<api::DeviceControlResponse> {
        self.client.device_control(device).await
    }

    async fn release_device_control(&self, device: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        self.client.release_device_control(device).await
    }

    async fn resolve_device_model(&self, device: &str) -> TrailClientResult<DeviceModelDescriptor> {
        self.client.resolve_device_model(device).await
    }

    async fn download_device_model(&self, model: &DeviceModelDescriptor) -> TrailClientResult<PathBuf> {
        self.client.download_device_model(model, None).await
    }

    async fn prepare_device(&self, device: &str) -> TrailClientResult<DevicePrepareReceipt> {
        self.client.prepare_device(device, true).await
    }

    async fn forget_device(&self, device: &str) -> TrailClientResult<DeviceForgetReceipt> {
        self.client.forget_device(device).await
    }

    async fn delete_device(&self, device: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        self.client.delete_device(device).await
    }

    async fn use_device(&self, device: &str) -> TrailClientResult<DeviceUseReceipt> {
        self.client.use_device(device).await
    }

    async fn release_device(&self, device: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        self.client.release_device(device).await
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        self.client.physical_device_preferences().await
    }

    async fn set_physical_device_preferences(
        &self,
        preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        self.client.set_physical_device_preferences(preferences).await
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        self.client.sessions().await
    }

    async fn probe_session(&self, device_id: &str) -> TrailClientResult<SessionProbeResult> {
        self.client.probe_session(device_id).await
    }

    async fn present_device(&self, device_id: &str) -> TrailClientResult<DevicePresentationResult> {
        self.client.present_device(device_id).await
    }

    async fn diagnose_device_frame(&self, device_id: &str) -> TrailClientResult<DeviceShellFrameDiagnosisReport> {
        self.client.diagnose_device_frame(device_id).await
    }

    async fn repair_device_frame(
        &self,
        device_id: &str,
        confirmed: bool,
    ) -> TrailClientResult<DeviceShellFrameRepairReport> {
        self.client.repair_device_frame(device_id, confirmed).await
    }

    async fn device_fold(&self, device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        self.client.device_fold(device_id).await
    }

    async fn change_device_fold(
        &self,
        device_id: &str,
        target: DeviceFoldTarget,
        orientation: Option<api::DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        self.client.change_device_fold(device_id, target, orientation, sweep_milliseconds).await
    }

    async fn change_device_orientation(
        &self,
        device_id: &str,
        orientation: api::DevicePhysicalOrientation,
    ) -> TrailClientResult<DeviceOrientationChangeResult> {
        self.client.change_device_orientation(device_id, orientation).await
    }

    async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        self.client.device_rotation_lock(device_id).await
    }

    async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        self.client.set_device_rotation_lock(device_id, automatic).await
    }

    async fn start_capture(
        &self,
        device_id: &str,
        kind: api::CaptureKind,
        application_id: Option<&str>,
        device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        self.client.start_capture(device_id, kind, application_id, device_sound).await
    }

    async fn stop_capture(&self, capture_id: &str) -> TrailClientResult<CaptureResult> {
        self.client.stop_capture(capture_id).await
    }

    async fn list_captures(
        &self,
        device_id: Option<&str>,
        kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        self.client.list_captures(device_id, kind).await
    }

    async fn export_capture(
        &self,
        capture: &CaptureReference,
        options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        self.client.export_capture(capture, options).await
    }

    async fn read_capture(&self, capture: &CaptureReference) -> TrailClientResult<CaptureResult> {
        self.client.read_capture(capture).await
    }

    async fn import_capture(&self, path: &str) -> TrailClientResult<CaptureImportResult> {
        self.client.import_capture(path).await
    }

    async fn delete_captures(&self, ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        self.client.delete_captures(ids).await
    }

    async fn list_crashes(&self, query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        self.client.list_crashes(query).await
    }

    async fn read_crash(
        &self,
        id: &str,
        detail: api::CrashDetail,
        wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        self.client.read_crash(id, detail, wait).await
    }

    async fn export_crash(&self, id: &str, destination: &str) -> TrailClientResult<CrashExportResult> {
        self.client.export_crash(id, destination).await
    }

    async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        self.client.export_diagnostics(destination, note).await
    }

    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        self.client.quit_settings().await
    }

    async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        self.client.change_quit_settings(keep_in_menu_bar, devices_on_quit).await
    }

    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        self.client.capture_settings().await
    }

    async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        self.client.change_capture_settings(records_device_sound, sound_reminder_suppressed).await
    }

    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        self.client.platform_setup().await
    }

    async fn start_platform_setup(
        &self,
        platform: api::DevicePlatform,
        confirm: bool,
        build: Option<&str>,
        model: Option<&str>,
        accepted_licenses: &[String],
        system_version: Option<&str>,
        device_name: Option<&str>,
        components: &[String],
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        let start = TrailPlatformSetupStart {
            platform: known(DevicePlatform::ALL.into_iter().find(|known| known.as_str() == platform.as_str()))?,
            confirm,
            build: build.map(str::to_owned),
            model: model.map(str::to_owned),
            accepted_licenses: accepted_licenses.to_vec(),
            system_version: system_version.map(str::to_owned),
            device_name: device_name.map(str::to_owned),
            components: components.to_vec(),
        };
        self.client.start_platform_setup(start).await
    }

    async fn remove_platform_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        self.client.remove_platform_component(platform, component, confirm).await
    }

    async fn platform_setup_license(
        &self,
        platform: api::DevicePlatform,
        id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        self.client.platform_setup_license(platform, id).await
    }

    async fn cancel_platform_setup(
        &self,
        platform: api::DevicePlatform,
        component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        self.client.cancel_platform_setup(platform, component).await
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        self.client.detect_platform_setup().await
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        self.client.toolsets().await
    }

    async fn set_toolsets(&self, toolsets: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        self.client.set_toolsets(toolsets).await
    }

    async fn delete_crashes(&self, deletion: CrashDeletion) -> TrailClientResult<CrashDeleteResult> {
        self.client.delete_crashes(deletion).await
    }

    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        self.client.tool_capabilities(device_id).await
    }

    async fn read_log_backfill(
        &self,
        device_id: &str,
        scope: api::LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
        source: Option<api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        self.client.read_log_backfill(device_id, scope, application_id, limit, lookback_seconds, source).await
    }

    async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        self.client.export_log_archive(device_id, lookback_seconds, destination_directory).await
    }

    async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        self.client.list_app_data_sources(device_id, application_id).await
    }

    async fn read_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        self.client.read_app_data_content(device_id, application_id, source_id).await
    }

    async fn read_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailClientResult<AppDataTableResult> {
        self.client
            .read_app_data_table(device_id, application_id, source_id, table, offset, limit, include_internal)
            .await
    }

    async fn follow_logs(
        &self,
        device_id: &str,
        scope: api::LogBackfillScope,
        application_id: Option<&str>,
        source: Option<api::LogSource>,
    ) -> TrailClientResult<CommandLogFollow> {
        let scope = known(LogBackfillScope::from_raw(scope.as_str()))?;
        let source = source.map(|source| known(LogSource::from_raw(source.as_str()))).transpose()?;
        let follow = self.client.follow_logs(device_id, scope, application_id, source).await?;
        let closer = Box::new(follow.closer());
        Ok(CommandLogFollow { opened: follow.opened, events: follow.events.boxed(), closer })
    }

    async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        self.client.sample_performance(device_id, application_id, process_id).await
    }

    async fn capture_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        self.client.capture_accessibility_tree(device_id, detail, application_id, include).await
    }

    async fn accessibility_hit_test(
        &self,
        device_id: &str,
        point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        self.client.accessibility_hit_test(device_id, point).await
    }

    async fn read_accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.client.read_accessibility_settings(device_id, mode).await
    }

    async fn apply_accessibility_setting(
        &self,
        device_id: &str,
        key: api::AccessibilitySettingKey,
        value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        self.client.apply_accessibility_setting(device_id, key, value).await
    }

    async fn restore_accessibility_settings(
        &self,
        device_id: &str,
        settings: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.client.restore_accessibility_settings(device_id, settings).await
    }

    async fn restart_accessibility_service(
        &self,
        device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        self.client.restart_accessibility_service(device_id).await
    }

    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        place: Option<LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        self.client.set_location(device_id, latitude, longitude, place.as_ref()).await
    }

    async fn clear_location(&self, device_id: &str) -> TrailClientResult<LocationMutationResult> {
        self.client.clear_location(device_id).await
    }

    async fn remote_access(&self, action: RemoteAccessAction) -> TrailClientResult<TrailRemoteAccessStatus> {
        let client = &self.client;
        let status = client.perform_remote_access(action).await?;
        // Only link requests show a comparison code here.
        Ok(client.marking_pending_requests_shown(status).await)
    }

    async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        self.client.network_sharing().await
    }

    async fn change_network_sharing(
        &self,
        change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        self.client.change_network_sharing(change).await
    }

    async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        self.client.start_network_sharing_invitation().await
    }

    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        self.client.web_mirror().await
    }

    async fn change_web_mirror(&self, enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        self.client.change_web_mirror(enabled).await
    }

    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        self.client.simulator_profile_catalog().await
    }

    async fn simulator_profile(
        &self,
        device_id: Option<&str>,
        bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        self.client.simulator_profile(device_id, bundle_id).await
    }

    async fn change_simulator_profile(
        &self,
        change: TrailSimulatorProfileChange,
        device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        self.client.change_simulator_profile(change, device_id).await
    }

    async fn measure_simulator_profile(
        &self,
        device_id: &str,
        top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        self.client.measure_simulator_profile(device_id, top_count).await
    }

    async fn list_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.client.list_app_permissions(device_id, bundle_id).await
    }

    async fn set_app_permission(
        &self,
        device_id: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        self.client.set_app_permission(device_id, bundle_id, kind, status).await
    }

    async fn reset_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.client.reset_app_permissions(device_id, bundle_id).await
    }

    async fn detect_biometric_prompt(&self, device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        self.client.detect_biometric_prompt(device_id).await
    }

    async fn biometric_enrollment(&self, device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        self.client.biometric_enrollment(device_id).await
    }

    async fn set_biometric_enrollment(
        &self,
        device_id: &str,
        enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        self.client.set_biometric_enrollment(device_id, enrolled).await
    }

    async fn respond_to_biometric_prompt(
        &self,
        device_id: &str,
        outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        self.client.respond_to_biometric_prompt(device_id, outcome).await
    }

    async fn read_clipboard(&self, device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        self.client.read_clipboard(device_id).await
    }

    async fn write_clipboard(&self, device_id: &str, text: &str) -> TrailClientResult<ClipboardWriteResult> {
        self.client.write_clipboard(device_id, text).await
    }

    async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        self.client.configure_network_proxy(device_id, &configuration).await
    }

    async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        self.client.clear_network_proxy(device_id).await
    }

    async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        self.client.probe_network_proxy(device_id, traffic_id, application_id).await
    }

    async fn open_network_events(
        &self,
        device_id: &str,
        traffic_id: &str,
    ) -> TrailClientResult<CommandNetworkEventStream> {
        let stream = self.client.open_network_events(device_id, traffic_id).await?;
        let closer = Box::new(stream.closer());
        let opened = stream.opened.clone();
        // The stream travels with its events, since dropping it closes it.
        let events = futures_util::stream::unfold(stream, |mut stream| async move {
            stream.events.next().await.map(|event| (event, stream))
        });
        Ok(CommandNetworkEventStream { opened, events: events.boxed(), closer })
    }

    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        self.client.start_network_traffic_relaunching(device_id, application_id, traffic_id, relaunch).await
    }

    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.client.network_traffic_state(device_id).await
    }

    async fn react_native_status(&self, device_id: &str, application_id: &str) -> TrailClientResult<ReactNativeStatus> {
        self.client.react_native_status(device_id, application_id).await
    }

    async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.client.reconnect_react_native(device_id, application_id).await
    }

    async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.client.stop_network_traffic(device_id).await
    }

    async fn microphone(&self, device_id: &str) -> TrailClientResult<MicrophoneState> {
        self.client.microphone(device_id).await
    }

    async fn set_microphone(
        &self,
        device_id: &str,
        selection: MicrophoneSelection,
    ) -> TrailClientResult<MicrophoneState> {
        self.client.set_microphone(&selection, device_id).await
    }

    async fn sound_output(&self, device_id: &str) -> TrailClientResult<SoundOutputState> {
        self.client.sound_output(device_id).await
    }

    async fn change_sound_output(
        &self,
        device_id: &str,
        change: SoundOutputChange,
    ) -> TrailClientResult<SoundOutputState> {
        self.client.change_sound_output(&change, device_id).await
    }

    async fn microphone_driver(&self) -> TrailClientResult<MicrophoneDriverState> {
        self.client.microphone_driver().await
    }

    async fn change_microphone_driver(
        &self,
        action: MicrophoneDriverAction,
        restart_simulators: bool,
    ) -> TrailClientResult<MicrophoneDriverState> {
        let action = match action {
            MicrophoneDriverAction::Install => trail_client_models::MicrophoneDriverAction::Install,
            MicrophoneDriverAction::Remove => trail_client_models::MicrophoneDriverAction::Remove,
        };
        self.client.change_microphone_driver(action, restart_simulators, None).await
    }

    async fn describe_camera(&self, device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        self.client.describe_camera(device_id).await
    }

    async fn set_camera_source(
        &self,
        device_id: &str,
        selection: CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        self.client.set_camera_source(device_id, &selection).await
    }

    async fn confirm_camera_active(&self, device_id: &str) -> TrailClientResult<CameraActivationConfirmationResult> {
        self.client.confirm_camera_active(device_id).await
    }

    async fn clear_camera(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.client.clear_camera(device_id).await
    }

    async fn camera_runtime_health(&self, device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        self.client.camera_runtime_health(device_id).await
    }

    async fn host_cameras(&self, device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        self.client.host_cameras(device_id).await
    }

    async fn restart_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.client.restart_camera_runtime(device_id).await
    }

    async fn release_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.client.release_camera_runtime(device_id).await
    }

    async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: api::CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        let format = known(CameraPreviewFormat::from_raw(format.as_str()))?;
        self.client.capture_camera_preview(device_id, max_width, format).await
    }

    async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<CameraCodesResult> {
        self.client.read_camera_codes(device_id).await
    }

    async fn open_session_hold(&self, device_id: &str) -> TrailClientResult<CommandSessionHold> {
        let hold = self.client.open_session_hold(device_id).await?;
        let releaser = Box::new(hold.releaser());
        Ok(CommandSessionHold { acquired_session: hold.acquired_session, events: hold.events.boxed(), releaser })
    }

    async fn open_screen_stream(&self, device_id: &str) -> TrailClientResult<CommandScreenStream> {
        let stream = Arc::new(self.client.open_screen_stream(device_id).await?);
        let events = futures_util::stream::unfold(stream.events(), |mut events| async move {
            events.next().await.transpose().map(|event| (event, events))
        });
        Ok(CommandScreenStream {
            opened: stream.opened.clone(),
            events: events.boxed(),
            closer: Box::new(HeldScreenStream(stream)),
        })
    }

    async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        self.client.screen_info(device_id).await
    }

    async fn protected_screen(&self, device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        self.client.protected_screen_result(device_id).await
    }

    async fn full_page_screenshot(
        &self,
        device_id: &str,
        request: trail_client_models::ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        self.client.full_page_screenshot(device_id, request).await
    }

    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        self.client.capture_screen_image(device_id).await
    }

    async fn capture_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<PerceptionSnapshot> {
        self.client.capture_perception_snapshot(device_id, application_id).await
    }

    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        layers: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        self.client.capture_agent_perception_snapshot(device_id, application_id, layers).await
    }

    async fn perform_input(
        &self,
        device_id: &str,
        action: InputAction,
        completion: InputCompletionPolicy,
        scroll_into_view: bool,
        expect_screen_reader: Option<api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        self.client.perform_input(device_id, action, completion, scroll_into_view, expect_screen_reader).await
    }

    async fn scroll(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        self.client.scroll_agent(device_id, request).await
    }

    async fn wait_for_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        completion: InputCompletionPolicy,
        after: Option<ObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.client.wait_for_screen(device_id, application_id, &completion, after.as_ref(), None, true).await
    }

    async fn wait_for_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.client
            .wait_for_agent_element(
                device_id,
                application_id,
                condition,
                timeout_milliseconds,
                poll_interval_milliseconds,
            )
            .await
    }
}

#[async_trait]
impl ApplicationEnvironment for LiveEnvironment {
    async fn list(&self, device_id: &str) -> TrailClientResult<ApplicationList> {
        self.client.list_applications(device_id).await
    }

    async fn context(&self, device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        self.client.application_context(device_id).await
    }

    async fn select(&self, device_id: &str, application_id: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.select_application(device_id, application_id).await
    }

    async fn install(&self, device_id: &str, bundle: &Path) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.install_application(device_id, bundle).await
    }

    async fn uninstall(&self, device_id: &str, application_id: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.uninstall_application(device_id, application_id).await
    }

    async fn launch(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.launch_application(device_id, application_id, &options).await
    }

    async fn activate(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.activate_application(device_id, application_id).await
    }

    async fn terminate(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.terminate_application(device_id, application_id).await
    }

    async fn reset(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.reset_application(device_id, application_id).await
    }

    async fn perform_notification(
        &self,
        device_id: &str,
        action: trail_client::NotificationAction,
    ) -> TrailClientResult<trail_client::NotificationReceipt> {
        self.client.perform_notification(device_id, action).await
    }

    async fn open_url(&self, device_id: &str, url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.open_url(device_id, url).await
    }

    async fn icon(&self, device_id: &str, application_id: &str) -> TrailClientResult<ApplicationIconResult> {
        self.client.application_icon(device_id, application_id, None).await
    }

    async fn clear_data(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.client.clear_application_data(device_id, application_id).await
    }

    async fn details(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailClientResult<ApplicationDetails> {
        self.client.application_details(device_id, application_id, include_data_size).await
    }

    async fn export(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        destination: &Path,
    ) -> TrailClientResult<ApplicationExport> {
        self.client.export_application(device_id, application_id, destination).await
    }

    async fn microphone_presets(&self, application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        self.client.microphone_presets(application_id).await
    }

    async fn save_microphone_preset(&self, preset: MicrophonePreset) -> TrailClientResult<MicrophonePresetCollection> {
        self.client.save_microphone_preset(&preset).await
    }

    async fn delete_microphone_preset(
        &self,
        application_id: &str,
        id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        self.client.delete_microphone_preset(id, application_id).await
    }

    async fn saved_deep_links(&self, application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        self.client.saved_deep_links(application_id).await
    }

    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        self.client.save_deep_link(application_id, name, url).await
    }

    async fn delete_deep_link(&self, application_id: &str, link_id: &str) -> TrailClientResult<SavedDeepLinkDeletion> {
        self.client.delete_saved_deep_link(application_id, link_id).await
    }
}

#[async_trait]
impl LocationEnvironment for LiveEnvironment {
    async fn current(&self, device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        self.client.current_location(device_id).await
    }

    async fn places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        self.client.location_places().await
    }

    async fn save_place(
        &self,
        id: Option<Uuid>,
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
        pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        self.client.save_location_place(id, name, detail, coordinates, place_id, pinned).await
    }

    async fn set_place_pinned(&self, id: Uuid, pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        self.client.set_location_place_pinned(id, pinned).await
    }

    async fn search(
        &self,
        query: &str,
        device_id: Option<&str>,
        limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        self.client.search_location_places(query, device_id, limit).await
    }

    async fn delete_place(&self, id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        self.client.delete_location_place(id).await
    }

    async fn start_trip(
        &self,
        device_id: &str,
        destination: LocationTripDestination,
        mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        self.client.start_location_trip(device_id, &destination, mode).await
    }

    async fn trip(&self, device_id: &str) -> TrailClientResult<LocationTripStatus> {
        self.client.location_trip(device_id).await
    }

    async fn control_trip(
        &self,
        device_id: &str,
        action: api::LocationTripControlAction,
        mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        self.client.control_location_trip(device_id, action, mode).await
    }
}

#[async_trait]
impl NetworkEnvironment for LiveEnvironment {
    async fn flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: api::NetworkFlowQueryOperation,
        flow_id: Option<&str>,
        limit: i64,
        filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        self.client.query_network_flows(device_id, traffic_id, operation, flow_id, limit, filter).await
    }

    async fn body(
        &self,
        traffic_id: &str,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        let direction = match direction {
            NetworkBodyDirection::Request => trail_client_models::NetworkBodyDirection::Request,
            NetworkBodyDirection::Response => trail_client_models::NetworkBodyDirection::Response,
        };
        self.client.read_network_flow_body(traffic_id, flow_id, direction).await
    }

    async fn har(&self, traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        self.client.export_network_har(traffic_id).await
    }

    async fn condition_state(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.client.network_condition_state(traffic_id).await
    }

    async fn apply_condition(
        &self,
        traffic_id: &str,
        condition: NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        self.client.apply_network_condition(traffic_id, &condition).await
    }

    async fn clear_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.client.clear_network_condition(traffic_id).await
    }

    async fn reconcile_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.client.reconcile_network_condition(traffic_id).await
    }
}

#[async_trait]
impl ScreenReaderEnvironment for LiveEnvironment {
    async fn state(&self, device_id: &str, enabled: Option<bool>) -> TrailClientResult<ScreenReaderStateResult> {
        self.client.screen_reader_state(device_id, enabled).await
    }

    async fn command(
        &self,
        device_id: &str,
        command: api::ScreenReaderCommand,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        self.client.perform_screen_reader_command(device_id, command).await
    }

    async fn move_cursor(
        &self,
        device_id: &str,
        target: ScreenReaderCursorTarget,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        self.client.move_screen_reader_cursor(device_id, &target).await
    }

    async fn read(
        &self,
        device_id: &str,
        kind: api::ScreenReaderReadKind,
        after: Option<u64>,
    ) -> TrailClientResult<ScreenReaderReadResult> {
        self.client.read_screen_reader(device_id, kind, after).await
    }

    async fn set_speech_rate(&self, device_id: &str, rate: f64) -> TrailClientResult<ScreenReaderStateResult> {
        self.client.set_screen_reader_speech_rate(device_id, rate).await
    }

    async fn set_caption_panel(&self, device_id: &str, visible: bool) -> TrailClientResult<ScreenReaderStateResult> {
        self.client.set_screen_reader_caption_panel(device_id, visible).await
    }
}

#[async_trait]
impl RegionalEnvironment for LiveEnvironment {
    async fn read_regional(&self, device_id: &str) -> TrailClientResult<RegionalSettingsResult> {
        self.client.regional_settings(device_id).await
    }

    async fn change_regional(
        &self,
        device_id: &str,
        changes: RegionalChanges,
        relaunch_arguments: &[String],
        dry_run: bool,
    ) -> TrailClientResult<RegionalChangeResult> {
        if dry_run {
            self.client.preview_regional_changes(device_id, &changes).await
        } else {
            self.client.apply_regional_changes(device_id, &changes, relaunch_arguments).await
        }
    }
}

#[async_trait]
impl DevicePairingEnvironment for LiveEnvironment {
    async fn start_pairing(
        &self,
        method: api::PhysicalDevicePairingMethod,
        code: Option<&str>,
        address: Option<&str>,
    ) -> TrailClientResult<PhysicalDevicePairingTicket> {
        self.client.start_physical_device_pairing(api::DevicePlatform::Android, method, code, address).await
    }

    async fn read_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairingTicket> {
        self.client.physical_device_pairing(id).await
    }

    async fn cancel_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairing> {
        self.client.cancel_physical_device_pairing(id).await
    }

    async fn connect(&self, address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.client.connect_physical_device(api::DevicePlatform::Android, address).await
    }

    async fn disconnect(&self, address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.client.disconnect_physical_device(api::DevicePlatform::Android, address).await
    }

    async fn disconnect_device(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.client.disconnect_device_wifi(device_id).await
    }

    async fn use_over_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.client.use_device_over_wifi(device_id).await
    }

    /// One line typed with echo off, the prompt on standard error. `None` when standard input is
    /// not a terminal or ends before a line. Ctrl+C restores the terminal and interrupts the process.
    fn read_secret(&self, prompt: &str) -> TrailClientResult<Option<String>> {
        if !std::io::stdin().is_terminal() {
            return Ok(None);
        }
        self.write_standard_error(prompt);
        // Nothing of the typed text is written back, so only the line break is left to do.
        let line = rpassword::read_password_with_config(rpassword::ConfigBuilder::new().output_discard().build());
        self.write_standard_error("\n");
        match line {
            Ok(line) => Ok(Some(line)),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {
                Err(TrailClientError::new(TrailClientErrorCode::Cancelled, "The command was interrupted."))
            }
            Err(error) => {
                LOG.debug("The secret was not read.", &[("error", LogValue::private(error.to_string()))]);
                Ok(None)
            }
        }
    }

    fn standard_input_is_tty(&self) -> TrailClientResult<bool> {
        Ok(std::io::stdin().is_terminal())
    }

    fn standard_output_is_tty(&self) -> TrailClientResult<bool> {
        Ok(std::io::stdout().is_terminal())
    }

    fn open_desktop_link(&self, url: &str) -> TrailClientResult<()> {
        TrailDesktopLink::open(url, None)
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        self.client.restart_adb_server().await
    }
}

#[async_trait]
impl ScenarioEnvironment for LiveEnvironment {
    async fn validate_scenario(&self, source: &str, file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        self.client.validate_scenario(source, file_name).await
    }

    async fn start_scenario(
        &self,
        device_id: &str,
        source: &str,
        file_name: &str,
        variables: &BTreeMap<String, String>,
        evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        self.client.start_scenario_run(device_id, source, file_name, variables, evidence).await
    }

    async fn follow_scenario(
        &self,
        device_id: &str,
        run_id: &str,
        progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        self.client.follow_scenario_run(device_id, run_id, None, progress).await
    }

    async fn read_scenario(&self, selector: TrailScenarioRunSelector) -> TrailClientResult<TrailScenarioRunResult> {
        self.client.read_scenario_run(&selector).await
    }

    async fn cancel_scenario(&self, selector: TrailScenarioRunSelector) -> TrailClientResult<TrailScenarioRunResult> {
        self.client.cancel_scenario_run(&selector).await
    }

    async fn scenario_schema(&self) -> TrailClientResult<Vec<u8>> {
        self.client.scenario_schema().await
    }
}

#[async_trait]
impl BatchEnvironment for LiveEnvironment {
    async fn run_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
    ) -> TrailClientResult<TrailActionBatchResult> {
        // `@eN` in a step means what this client's last screen showed, as with `trail tap @e3`.
        self.client.run_action_batch(device_id, steps, secrets, batch_id, true).await
    }

    async fn read_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        self.client.read_action_batch(batch_id).await
    }

    async fn cancel_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchResult> {
        self.client.cancel_action_batch(batch_id).await
    }

    async fn assert_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<TrailElementAssertion> {
        let poll = Some(poll_interval_milliseconds);
        self.client.assert_element(device_id, application_id, &condition, timeout_milliseconds, poll, true).await
    }
}

#[async_trait]
impl UpdateEnvironment for LiveEnvironment {
    fn installed_version(&self) -> TrailClientResult<TrailProductVersion> {
        Ok(TrailProductVersion::current())
    }

    async fn check_for_update(&self) -> TrailClientResult<UpdateStatus> {
        let installed = ProductVersion::new(TrailProductVersion::current().as_str());
        let url = feed_url(&|name| std::env::var(name).ok()).map_err(update_feed_error)?;
        let feed = fetch_feed(url, DEFAULT_FEED_TIMEOUT).await.map_err(update_feed_error)?;
        let status = update_status(installed, &feed, SystemRelease::host()).map_err(update_feed_error)?;
        Ok(UpdateStatus {
            installed: TrailProductVersion::new(status.installed.0),
            latest: TrailProductVersion::new(status.latest.0),
            is_update_available: status.is_update_available,
            download_url: status.download_url,
            minimum_system_version: status.minimum_system_version,
            length: status.length,
            requires_newer_system: status.requires_newer_system,
        })
    }

    fn request_install(&self, application: &Path) -> TrailClientResult<()> {
        let token = TrailUpdateRequestToken::in_data_home(&self.client.configuration.data_directory).issue().map_err(
            |error| {
                LOG.debug("The update token was not written.", &[("error", LogValue::private(error.to_string()))]);
                TrailClientError::new(TrailClientErrorCode::Internal, "The update request could not be written.")
            },
        )?;
        TrailDesktopLink::open(&TrailDesktopLink::update_install(&token), Some(application))
    }
}

fn update_feed_error(error: TrailUpdateFeedError) -> TrailClientError {
    let message = error.to_string();
    match error {
        TrailUpdateFeedError::InvalidFeedUrl(_) => {
            TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
        }
        TrailUpdateFeedError::Network(_) | TrailUpdateFeedError::HttpStatus(_) => {
            TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, message)
                .retryable(true)
                .detail("remediation", "Check the connection and run `trail update` again.")
        }
        TrailUpdateFeedError::MalformedFeed(_) | TrailUpdateFeedError::NoItems => {
            TrailClientError::new(TrailClientErrorCode::Internal, message)
        }
    }
}

#[async_trait]
impl ObservationEnvironment for LiveEnvironment {
    fn instances(&self) -> Events<TrailObserved<api::AppInstancesResponse>> {
        self.client.observe(TrailObservationTopic::instances()).boxed()
    }

    fn devices(&self) -> Events<TrailObserved<api::DeviceListResponse>> {
        self.client.observe(TrailObservationTopic::devices()).boxed()
    }

    fn sessions(&self) -> Events<TrailObserved<api::ObserveSessionsValue>> {
        self.client.observe(TrailObservationTopic::sessions()).boxed()
    }

    fn application_context(&self, device_id: &str) -> Events<TrailObserved<api::ApplicationContextResponse>> {
        self.client.observe(TrailObservationTopic::application_context(device_id)).boxed()
    }

    fn crashes(&self) -> Events<TrailObserved<api::ObserveCrashesEvent>> {
        self.client.observe(TrailObservationTopic::crashes()).boxed()
    }

    fn captures(&self) -> Events<TrailObserved<api::CaptureListResponse>> {
        self.client.observe(TrailObservationTopic::captures()).boxed()
    }

    fn device_art(&self) -> Events<TrailObserved<api::ObserveDeviceArtValue>> {
        self.client.observe(TrailObservationTopic::device_art()).boxed()
    }

    fn command_link(&self) -> Events<TrailObserved<api::ObserveCommandLinkValue>> {
        self.client.observe(TrailObservationTopic::command_link()).boxed()
    }

    fn device_pairings(&self) -> Events<TrailObserved<api::PhysicalDevicePairingsResponse>> {
        self.client.observe(TrailObservationTopic::device_pairings()).boxed()
    }

    fn adb_local_network_blocked(&self) -> Events<TrailObserved<bool>> {
        self.client.observe(TrailObservationTopic::adb_local_network_blocked()).boxed()
    }

    fn adb_server_restart_offered(&self) -> Events<TrailObserved<bool>> {
        self.client.observe(TrailObservationTopic::adb_server_restart_offered()).boxed()
    }

    fn host_readiness(&self) -> Events<TrailObserved<api::HostReadinessResponse>> {
        self.client.observe(TrailObservationTopic::host_readiness()).boxed()
    }

    fn physical_device_preferences(&self) -> Events<TrailObserved<api::PhysicalDevicePreferencesResponse>> {
        self.client.observe(TrailObservationTopic::physical_device_preferences()).boxed()
    }

    fn device_drivers(&self, device_id: &str) -> Events<TrailObserved<api::DeviceDriversResponse>> {
        self.client.observe(TrailObservationTopic::device_drivers(device_id)).boxed()
    }

    fn scenario_run(&self, device_id: &str) -> Events<TrailObserved<api::ScenarioRunResponse>> {
        self.client.observe(TrailObservationTopic::scenario_run(device_id)).boxed()
    }

    fn quit_settings(&self) -> Events<TrailObserved<api::QuitSettingsResponse>> {
        self.client.observe(TrailObservationTopic::quit_settings()).boxed()
    }

    fn capture_settings(&self) -> Events<TrailObserved<api::CaptureSettings>> {
        self.client.observe(TrailObservationTopic::capture_settings()).boxed()
    }

    fn platform_setup(&self) -> Events<TrailObserved<api::PlatformSetupResponse>> {
        self.client.observe(TrailObservationTopic::platform_setup()).boxed()
    }

    fn toolsets(&self) -> Events<TrailObserved<api::ToolsetsResponse>> {
        self.client.observe(TrailObservationTopic::toolsets()).boxed()
    }

    fn network_sharing(&self) -> Events<TrailObserved<api::NetworkSharingStatus>> {
        self.client.observe(TrailObservationTopic::network_sharing()).boxed()
    }

    fn web_mirror(&self) -> Events<TrailObserved<api::WebMirrorStatus>> {
        self.client.observe(TrailObservationTopic::web_mirror()).boxed()
    }

    fn microphone(&self, device_id: &str) -> Events<TrailObserved<api::MicrophoneState>> {
        self.client.observe(TrailObservationTopic::microphone(device_id)).boxed()
    }

    fn microphone_presets(&self, application_id: &str) -> Events<TrailObserved<api::MicrophonePresetCollection>> {
        self.client.observe(TrailObservationTopic::microphone_presets(application_id)).boxed()
    }

    fn microphone_input_level(&self, input: Option<&str>) -> Events<TrailObserved<api::MicrophoneInputLevel>> {
        self.client.observe(TrailObservationTopic::microphone_input_level(input)).boxed()
    }

    fn sound_output(&self, device_id: &str) -> Events<TrailObserved<api::SoundOutputState>> {
        self.client.observe(TrailObservationTopic::sound_output(device_id)).boxed()
    }

    fn microphone_driver(&self) -> Events<TrailObserved<api::MicrophoneDriverState>> {
        self.client.observe(TrailObservationTopic::microphone_driver()).boxed()
    }

    fn camera(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::CameraRuntimeHealthResponse>>> {
        self.client.observe(TrailObservationTopic::camera(device_id)).boxed()
    }

    fn location_trip(&self, device_id: &str) -> Events<TrailObserved<api::LocationTripStatusResponse>> {
        self.client.observe(TrailObservationTopic::location_trip(device_id)).boxed()
    }

    fn location_trip_path(&self, device_id: &str) -> Events<TrailObserved<api::LocationTripPathResponse>> {
        self.client.observe(TrailObservationTopic::location_trip_path(device_id)).boxed()
    }

    fn location(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::LocationReadbackResponse>>> {
        self.client.observe(TrailObservationTopic::location(device_id)).boxed()
    }

    fn location_places(&self) -> Events<TrailObserved<api::LocationPlacesResponse>> {
        self.client.observe(TrailObservationTopic::location_places()).boxed()
    }

    fn deep_links(&self, application_id: &str) -> Events<TrailObserved<api::SavedDeepLinkCollectionResponse>> {
        self.client.observe(TrailObservationTopic::deep_links(application_id)).boxed()
    }

    fn app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataSourcesResponse>>> {
        self.client.observe(TrailObservationTopic::app_data_sources(device_id, application_id)).boxed()
    }

    fn app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataContentResponse>>> {
        self.client.observe(TrailObservationTopic::app_data_content(device_id, application_id, source_id)).boxed()
    }

    fn app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: u64,
        limit: Option<u64>,
        include_internal: bool,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataTableResponse>>> {
        self.client
            .observe(TrailObservationTopic::app_data_table(
                device_id,
                application_id,
                source_id,
                table,
                offset,
                limit,
                include_internal,
            ))
            .boxed()
    }

    fn permissions(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppPermissionsResponse>>> {
        self.client.observe(TrailObservationTopic::permissions(device_id, application_id)).boxed()
    }

    fn perception(
        &self,
        device_id: &str,
        application_id: &str,
        interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerceptionSnapshotResponse>>> {
        self.client.observe(TrailObservationTopic::perception(device_id, application_id, interval_milliseconds)).boxed()
    }

    fn accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
        interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilityTreeResponse>>> {
        self.client
            .observe(TrailObservationTopic::accessibility_tree(
                device_id,
                detail,
                application_id,
                include,
                interval_milliseconds,
            ))
            .boxed()
    }

    fn device_fold(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::DeviceFoldResponse>>> {
        self.client.observe(TrailObservationTopic::device_fold(device_id)).boxed()
    }

    fn device_rotation_lock(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::DeviceRotationLockResponse>>> {
        self.client.observe(TrailObservationTopic::device_rotation_lock(device_id)).boxed()
    }

    fn screen_gate(&self, device_id: &str) -> Events<TrailObserved<ScreenGate>> {
        self.client.observe(TrailObservationTopic::screen_gate(device_id)).boxed()
    }

    fn protected_screen(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ProtectedScreenResponse>>> {
        self.client.observe(TrailObservationTopic::protected_screen(device_id)).boxed()
    }

    fn device_lock(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::SessionProbeResponse>>> {
        self.client.observe(TrailObservationTopic::device_lock(device_id)).boxed()
    }

    fn biometric_prompt(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::BiometricPromptResponse>>> {
        self.client.observe(TrailObservationTopic::biometric_prompt(device_id)).boxed()
    }

    fn screen_reader(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenReaderStateResponse>>> {
        self.client.observe(TrailObservationTopic::screen_reader(device_id)).boxed()
    }

    fn screen_reader_cursor(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenReaderReadResponse>>> {
        self.client.observe(TrailObservationTopic::screen_reader_cursor(device_id)).boxed()
    }

    fn screen_reader_speech(&self, device_id: &str) -> Events<TrailObserved<api::ScreenReaderUtterance>> {
        self.client.observe(TrailObservationTopic::screen_reader_speech(device_id)).boxed()
    }

    fn performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<u32>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerformanceSampleResponse>>> {
        self.client.observe(TrailObservationTopic::performance(device_id, application_id, process_id)).boxed()
    }

    fn simulator_services(
        &self,
        device_id: &str,
        bundle_id: Option<&str>,
    ) -> Events<TrailObserved<TrailObservedReading<api::SimulatorProfileResponse>>> {
        self.client.observe(TrailObservationTopic::simulator_services(device_id, bundle_id)).boxed()
    }

    fn accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilitySettingsResponse>>> {
        self.client.observe(TrailObservationTopic::accessibility_settings(device_id, mode)).boxed()
    }

    fn react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ReactNativeStatusResponse>>> {
        self.client.observe(TrailObservationTopic::react_native(device_id, application_id)).boxed()
    }

    fn network_traffic(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::NetworkTrafficStateResponse>>> {
        self.client.observe(TrailObservationTopic::network_traffic(device_id)).boxed()
    }

    fn biometric_enrollment(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::BiometricEnrollmentResponse>>> {
        self.client.observe(TrailObservationTopic::biometric_enrollment(device_id)).boxed()
    }

    fn applications(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ApplicationListResponse>>> {
        self.client.observe(TrailObservationTopic::applications(device_id)).boxed()
    }

    fn regional(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::RegionalSettingsResponse>>> {
        self.client.observe(TrailObservationTopic::regional(device_id)).boxed()
    }

    fn network_condition(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::NetworkConditionStateResponse>>> {
        self.client.observe(TrailObservationTopic::network_condition(device_id)).boxed()
    }

    fn host_cameras(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::HostCameraCatalogResponse>>> {
        self.client.observe(TrailObservationTopic::host_cameras(device_id)).boxed()
    }

    fn screen_geometry(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::ScreenInfoResponse>>> {
        self.client.observe(TrailObservationTopic::screen_geometry(device_id)).boxed()
    }
}

#[async_trait]
impl CommandEnvironment for LiveEnvironment {
    fn variable(&self, name: &str) -> Option<String> {
        std::env::var(name).ok()
    }

    fn client_instance_id(&self) -> Option<String> {
        Some(self.client.client_instance_id.clone())
    }

    fn applications(&self) -> &dyn ApplicationEnvironment {
        self
    }
    fn location(&self) -> &dyn LocationEnvironment {
        self
    }
    fn network(&self) -> &dyn NetworkEnvironment {
        self
    }
    fn observe(&self) -> &dyn ObservationEnvironment {
        self
    }
    fn screen_reader(&self) -> &dyn ScreenReaderEnvironment {
        self
    }
    fn regional(&self) -> &dyn RegionalEnvironment {
        self
    }
    fn pairing(&self) -> &dyn DevicePairingEnvironment {
        self
    }
    fn scenario(&self) -> &dyn ScenarioEnvironment {
        self
    }
    fn batch(&self) -> &dyn BatchEnvironment {
        self
    }
    fn update(&self) -> &dyn UpdateEnvironment {
        self
    }

    fn current_directory(&self) -> PathBuf {
        std::env::current_dir().unwrap_or_else(|error| {
            LOG.debug("The current directory is unreadable.", &[("error", LogValue::private(error.to_string()))]);
            PathBuf::from(".")
        })
    }

    fn read_standard_input(&self) -> std::io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        std::io::stdin().lock().read_to_end(&mut bytes)?;
        Ok(bytes)
    }

    /// The error carries the [`TrailClientError`] to show; its kind is `AlreadyExists` for a file
    /// that was not to be replaced.
    fn write_file(&self, data: &[u8], destination: &Path, overwrite: bool) -> std::io::Result<()> {
        write_output(data, destination, overwrite)
    }

    async fn wait_for_interrupt(&self) {
        crate::interrupted().await;
    }

    async fn wait_for_duration(&self, duration: Duration) -> TrailClientResult<()> {
        tokio::time::sleep(duration).await;
        Ok(())
    }

    fn write_stream_output(&self, text: &str) -> std::io::Result<()> {
        let mut output = std::io::stdout().lock();
        output.write_all(text.as_bytes())?;
        output.flush()
    }

    fn write_standard_output(&self, text: &str) {
        if let Err(error) = self.write_stream_output(text) {
            LOG.debug("Standard output could not be written.", &[("error", LogValue::private(error.to_string()))]);
        }
    }

    fn write_standard_error(&self, text: &str) {
        if let Err(error) = std::io::stderr().lock().write_all(text.as_bytes()) {
            LOG.debug("Standard error could not be written.", &[("error", LogValue::private(error.to_string()))]);
        }
    }

    fn standard_error_is_tty(&self) -> bool {
        std::io::stderr().is_terminal()
    }

    fn take_daemon_notice(&self) -> Option<Notice> {
        self.client.take_daemon_notice()
    }

    fn command_link(&self) -> TrailCommandLink {
        TrailCommandLink::current()
    }
}

/// Writes a whole file or none of it. Without `overwrite` the finished file is published with one
/// exclusive hard link, so an existing file is never replaced and no partial one is seen.
fn write_output(data: &[u8], destination: &Path, overwrite: bool) -> std::io::Result<()> {
    let staging = destination.with_file_name(format!(".trail-screenshot-{}.tmp", Uuid::new_v4()));
    let written = std::fs::write(&staging, data).and_then(|()| {
        if overwrite {
            trail_host::replace_file(&staging, destination)
        } else {
            std::fs::hard_link(&staging, destination)
        }
    });
    if let Err(error) = std::fs::remove_file(&staging)
        && error.kind() != std::io::ErrorKind::NotFound
    {
        LOG.debug("Could not remove screenshot staging file", &[("error", LogValue::private(error.to_string()))]);
    }
    written.map_err(|error| {
        let path = destination.display().to_string();
        if !overwrite && destination.exists() {
            let failure = TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "The output file already exists. Pass --force to replace it.",
            )
            .detail("outputPath", path);
            return std::io::Error::new(std::io::ErrorKind::AlreadyExists, failure);
        }
        LOG.debug("The output file was not written.", &[("error", LogValue::private(error.to_string()))]);
        let failure = TrailClientError::new(
            TrailClientErrorCode::Internal,
            "The screenshot could not be written to the output path.",
        )
        .detail("outputPath", path)
        .cause(TrailClientErrorCode::Internal);
        std::io::Error::new(error.kind(), failure)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder() -> PathBuf {
        let folder = std::env::temp_dir().join(format!("trail-output-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    #[test]
    fn an_existing_output_is_replaced_only_when_asked() {
        let folder = folder();
        let file = folder.join("screen.png");
        write_output(b"first", &file, false).unwrap();

        let refused = write_output(b"second", &file, false).unwrap_err();
        assert_eq!(refused.kind(), std::io::ErrorKind::AlreadyExists);
        let shown = refused.into_inner().unwrap().downcast::<TrailClientError>().unwrap();
        assert_eq!(shown.message, "The output file already exists. Pass --force to replace it.");
        assert_eq!(shown.detail_value("outputPath"), Some(file.display().to_string().as_str()));
        assert_eq!(std::fs::read(&file).unwrap(), b"first");

        write_output(b"third", &file, true).unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), b"third");
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1, "no staging file is left");
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn a_folder_that_does_not_exist_is_a_write_failure() {
        let folder = folder();
        let failure = write_output(b"data", &folder.join("missing").join("screen.png"), false).unwrap_err();
        let shown = failure.into_inner().unwrap().downcast::<TrailClientError>().unwrap();
        assert_eq!(shown.message, "The screenshot could not be written to the output path.");
        std::fs::remove_dir_all(folder).unwrap();
    }
}
