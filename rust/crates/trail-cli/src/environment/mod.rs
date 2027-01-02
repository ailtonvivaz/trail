//! Everything a command needs from the outside: the daemon, the terminal and the machine. One
//! implementation talks to the real ones; tests give their own.
//!
//! Every operation has a default that fails saying it was not configured, so an implementation that
//! only needs a few says only those.

mod live;
mod process;
mod types;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use trail_api as api;
use trail_client::installation::TrailProductVersion;
use trail_client::{
    DaemonStatus, RunningDaemon, ScreenGate, TrailActionBatchStep, TrailClientResult, TrailObserved,
    TrailObservedReading,
};
use trail_client_models::{
    AccessibilityHitTestResult, AccessibilityServiceRestartResult, AccessibilitySettingMutationResult,
    AccessibilitySettingState, AccessibilitySettingsResult, AccessibilityTreeResult, ActionReceipt,
    AppDataContentResult, AppDataSourceList, AppDataTableResult, AppPermissionsResult, ApplicationContextSnapshot,
    ApplicationDetails, ApplicationExport, ApplicationIconResult, ApplicationLaunchOptions, ApplicationList,
    ApplicationOperationReceipt, BiometricEnrollmentResult, BiometricMatchResult, BiometricPromptResult,
    CameraActivationConfirmationResult, CameraCodesResult, CameraDescriptionResult, CameraMutationResult,
    CameraPreviewResult, CameraRuntimeHealthResult, CameraSourceSelection, CaptureDeleteResult, CaptureExportOptions,
    CaptureExportResult, CaptureImportResult, CaptureListResult, CaptureReference, CaptureResult, ClipboardReadResult,
    ClipboardWriteResult, CrashDeleteResult, CrashDeletion, CrashExportResult, CrashListQuery, CrashListResult,
    CrashReadResult, DaemonHealth, DaemonShutdownResult, DeviceDeleteReceipt, DeviceFoldChangeResult, DeviceFoldResult,
    DeviceFoldTarget, DeviceForgetReceipt, DeviceList, DeviceModelDescriptor, DeviceOrientationChangeResult,
    DevicePrepareReceipt, DevicePresentationResult, DeviceRestartReceipt, DeviceRotationLockResult,
    DeviceShellFrameDiagnosisReport, DeviceShellFrameRepairReport, DeviceStartReceipt, DeviceStopReceipt,
    DeviceTakeOverReceipt, DeviceUseReceipt, DeviceUseReleaseReceipt, ElementWaitCondition, HostCameraCatalogResult,
    HostReadinessReport, InputAction, InputCompletionPolicy, LocationCoordinates, LocationMutationResult,
    LocationPlace, LocationPlacesSnapshot, LocationReadbackResult, LocationSearchResult, LocationTripDestination,
    LocationTripStatus, LogArchiveExport, LogBackfillResult, MicrophoneDriverState, MicrophonePreset,
    MicrophonePresetCollection, MicrophoneSelection, MicrophoneState, NetworkBodyReadResult, NetworkCondition,
    NetworkConditionState, NetworkFlowQueryFilter, NetworkFlowQueryResult, NetworkHARExportResult,
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationResult, NetworkProxyProbeResult,
    NetworkTrafficState, NormalizedPoint, ObservationReference, PerceptionSnapshot, PerformanceSample, PermissionKind,
    PhysicalDeviceConnectionResult, PhysicalDevicePairing, PhysicalDevicePairingTicket, PhysicalDevicePreferences,
    ProtectedScreenResult, ReactNativeStatus, RegionalChangeResult, RegionalChanges, RegionalSettingsResult,
    SavedDeepLinkCollection, SavedDeepLinkDeletion, ScreenCapture, ScreenInfo, ScreenReaderCommandResult,
    ScreenReaderCursorTarget, ScreenReaderReadResult, ScreenReaderStateResult, ScrollRequest, ScrollResult,
    SessionList, SessionProbeResult, SoundOutputChange, SoundOutputState, SynchronizationWaitResult,
    ToolCapabilityReport, TrailActionBatchDetail, TrailActionBatchResult, TrailCaptureSettings, TrailElementAssertion,
    TrailNetworkSharingChange, TrailNetworkSharingInvitation, TrailNetworkSharingStatus, TrailPlatformSetupJob,
    TrailPlatformSetupLicenseText, TrailPlatformSetupSnapshot, TrailQuitSettings, TrailRemoteAccessStatus,
    TrailScenarioEvidence, TrailScenarioRunResult, TrailScenarioRunSelector, TrailScenarioRunStart,
    TrailScenarioValidation, TrailSimulatorMeasurement, TrailSimulatorProfile, TrailSimulatorProfileCatalog,
    TrailSimulatorProfileChange, TrailToolset, TrailToolsetSettings, TrailWebMirrorStatus,
};
use uuid::Uuid;

pub use live::LiveEnvironment;
pub use process::CommandEnvironment;
pub use types::*;

#[allow(clippy::too_many_arguments, reason = "each parameter is one the client operation takes")]
#[async_trait]
pub trait DaemonEnvironment: Send + Sync {
    async fn daemon_status(&self) -> TrailClientResult<DaemonStatus> {
        Err(unconfigured("No daemon status operation was configured."))
    }

    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        Err(unconfigured("No host readiness operation was configured."))
    }

    async fn daemon_health(&self) -> TrailClientResult<Option<DaemonHealth>> {
        Err(unconfigured("No daemon health operation was configured."))
    }

    async fn ensure_daemon(&self) -> TrailClientResult<RunningDaemon> {
        Err(unconfigured("No ensure daemon operation was configured."))
    }

    async fn shutdown_daemon(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        Err(unconfigured("No shutdown daemon operation was configured."))
    }

    async fn shutdown_daemon_and_devices(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        Err(unconfigured("No shutdown daemon and devices operation was configured."))
    }

    async fn instances(&self) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        Err(unconfigured("No app instance operation was configured."))
    }

    async fn instance(&self, _device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        Err(unconfigured("No app instance operation was configured."))
    }

    async fn open_instance(
        &self,
        _build: &str,
        _options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        Err(unconfigured("No app instance operation was configured."))
    }

    async fn discard_instance(&self, _device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        Err(unconfigured("No app instance operation was configured."))
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Err(unconfigured("No devices operation was configured."))
    }

    async fn start_device(&self, _device: &str, _cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        Err(unconfigured("No start device operation was configured."))
    }

    async fn stop_device(&self, _device: &str) -> TrailClientResult<DeviceStopReceipt> {
        Err(unconfigured("No stop device operation was configured."))
    }

    async fn restart_device(&self, _device: &str) -> TrailClientResult<DeviceRestartReceipt> {
        Err(unconfigured("No restart device operation was configured."))
    }

    async fn take_over_device(&self, _device: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        Err(unconfigured("No take over device operation was configured."))
    }

    async fn device_control(&self, _device: &str) -> TrailClientResult<api::DeviceControlResponse> {
        Err(unconfigured("No device control operation was configured."))
    }

    async fn release_device_control(&self, _device: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        Err(unconfigured("No release device control operation was configured."))
    }

    async fn resolve_device_model(&self, _device: &str) -> TrailClientResult<DeviceModelDescriptor> {
        Err(unconfigured("No resolve device model operation was configured."))
    }

    async fn download_device_model(&self, _model: &DeviceModelDescriptor) -> TrailClientResult<PathBuf> {
        Err(unconfigured("No download device model operation was configured."))
    }

    async fn prepare_device(&self, _device: &str) -> TrailClientResult<DevicePrepareReceipt> {
        Err(unconfigured("No prepare device operation was configured."))
    }

    async fn forget_device(&self, _device: &str) -> TrailClientResult<DeviceForgetReceipt> {
        Err(unconfigured("No forget device operation was configured."))
    }

    async fn delete_device(&self, _device: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        Err(unconfigured("No delete device operation was configured."))
    }

    async fn use_device(&self, _device: &str) -> TrailClientResult<DeviceUseReceipt> {
        Err(unconfigured("No use device operation was configured."))
    }

    async fn release_device(&self, _device: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        Err(unconfigured("No release device operation was configured."))
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        Err(unconfigured("No physical device preferences operation was configured."))
    }

    async fn set_physical_device_preferences(
        &self,
        _preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        Err(unconfigured("No set physical device preferences operation was configured."))
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        Err(unconfigured("No sessions operation was configured."))
    }

    async fn probe_session(&self, _device_id: &str) -> TrailClientResult<SessionProbeResult> {
        Err(unconfigured("No probe session operation was configured."))
    }

    async fn present_device(&self, _device_id: &str) -> TrailClientResult<DevicePresentationResult> {
        Err(unconfigured("No present device operation was configured."))
    }

    async fn diagnose_device_frame(&self, _device_id: &str) -> TrailClientResult<DeviceShellFrameDiagnosisReport> {
        Err(unconfigured("No diagnose device frame operation was configured."))
    }

    async fn repair_device_frame(
        &self,
        _device_id: &str,
        _confirmed: bool,
    ) -> TrailClientResult<DeviceShellFrameRepairReport> {
        Err(unconfigured("No repair device frame operation was configured."))
    }

    async fn device_fold(&self, _device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        Err(unconfigured("No device fold operation was configured."))
    }

    async fn change_device_fold(
        &self,
        _device_id: &str,
        _target: DeviceFoldTarget,
        _orientation: Option<api::DevicePhysicalOrientation>,
        _sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        Err(unconfigured("No change device fold operation was configured."))
    }

    async fn change_device_orientation(
        &self,
        _device_id: &str,
        _orientation: api::DevicePhysicalOrientation,
    ) -> TrailClientResult<DeviceOrientationChangeResult> {
        Err(unconfigured("No change device orientation operation was configured."))
    }

    async fn device_rotation_lock(&self, _device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        Err(unconfigured("No device rotation lock operation was configured."))
    }

    async fn set_device_rotation_lock(
        &self,
        _device_id: &str,
        _automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        Err(unconfigured("No set device rotation lock operation was configured."))
    }

    async fn start_capture(
        &self,
        _device_id: &str,
        _kind: api::CaptureKind,
        _application_id: Option<&str>,
        _device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        Err(unconfigured("No start capture operation was configured."))
    }

    async fn stop_capture(&self, _capture_id: &str) -> TrailClientResult<CaptureResult> {
        Err(unconfigured("No stop capture operation was configured."))
    }

    async fn list_captures(
        &self,
        _device_id: Option<&str>,
        _kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        Err(unconfigured("No list captures operation was configured."))
    }

    async fn export_capture(
        &self,
        _capture: &CaptureReference,
        _options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        Err(unconfigured("No export capture operation was configured."))
    }

    async fn read_capture(&self, _capture: &CaptureReference) -> TrailClientResult<CaptureResult> {
        Err(unconfigured("No read capture operation was configured."))
    }

    async fn import_capture(&self, _path: &str) -> TrailClientResult<CaptureImportResult> {
        Err(unconfigured("No import capture operation was configured."))
    }

    async fn delete_captures(&self, _ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        Err(unconfigured("No delete captures operation was configured."))
    }

    async fn list_crashes(&self, _query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        Err(unconfigured("No list crashes operation was configured."))
    }

    async fn read_crash(
        &self,
        _id: &str,
        _detail: api::CrashDetail,
        _wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        Err(unconfigured("No read crash operation was configured."))
    }

    async fn export_crash(&self, _id: &str, _destination: &str) -> TrailClientResult<CrashExportResult> {
        Err(unconfigured("No export crash operation was configured."))
    }

    async fn export_diagnostics(
        &self,
        _destination: Option<&Path>,
        _note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        Err(unconfigured("No export diagnostics operation was configured."))
    }

    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        Err(unconfigured("No quit settings operation was configured."))
    }

    async fn change_quit_settings(
        &self,
        _keep_in_menu_bar: Option<bool>,
        _devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        Err(unconfigured("No change quit settings operation was configured."))
    }

    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        Err(unconfigured("No capture settings operation was configured."))
    }

    async fn change_capture_settings(
        &self,
        _records_device_sound: Option<bool>,
        _sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        Err(unconfigured("No change capture settings operation was configured."))
    }

    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Err(unconfigured("No platform setup operation was configured."))
    }

    async fn start_platform_setup(
        &self,
        _platform: api::DevicePlatform,
        _confirm: bool,
        _build: Option<&str>,
        _model: Option<&str>,
        _accepted_licenses: &[String],
        _system_version: Option<&str>,
        _device_name: Option<&str>,
        _components: &[String],
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        Err(unconfigured("No start platform setup operation was configured."))
    }

    async fn remove_platform_component(
        &self,
        _platform: trail_client_models::DevicePlatform,
        _component: String,
        _confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        Err(unconfigured("No platform component removal was configured."))
    }

    async fn platform_setup_license(
        &self,
        _platform: api::DevicePlatform,
        _id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        Err(unconfigured("No platform setup license operation was configured."))
    }

    async fn cancel_platform_setup(
        &self,
        _platform: api::DevicePlatform,
        _component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        Err(unconfigured("No cancel platform setup operation was configured."))
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Err(unconfigured("No detect platform setup operation was configured."))
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        Err(unconfigured("No toolsets operation was configured."))
    }

    async fn set_toolsets(&self, _toolsets: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        Err(unconfigured("No set toolsets operation was configured."))
    }

    async fn delete_crashes(&self, _deletion: CrashDeletion) -> TrailClientResult<CrashDeleteResult> {
        Err(unconfigured("No delete crashes operation was configured."))
    }

    async fn tool_capabilities(&self, _device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        Err(unconfigured("No tool capabilities operation was configured."))
    }

    async fn read_log_backfill(
        &self,
        _device_id: &str,
        _scope: api::LogBackfillScope,
        _application_id: Option<&str>,
        _limit: i64,
        _lookback_seconds: i64,
        _source: Option<api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        Err(unconfigured("No read log backfill operation was configured."))
    }

    async fn export_log_archive(
        &self,
        _device_id: &str,
        _lookback_seconds: Option<i64>,
        _destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        Err(unconfigured("No export log archive operation was configured."))
    }

    async fn list_app_data_sources(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        Err(unconfigured("No list app data sources operation was configured."))
    }

    async fn read_app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        Err(unconfigured("No read app data content operation was configured."))
    }

    async fn read_app_data_table(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
        _table: &str,
        _offset: i64,
        _limit: i64,
        _include_internal: bool,
    ) -> TrailClientResult<AppDataTableResult> {
        Err(unconfigured("No read app data table operation was configured."))
    }

    async fn follow_logs(
        &self,
        _device_id: &str,
        _scope: api::LogBackfillScope,
        _application_id: Option<&str>,
        _source: Option<api::LogSource>,
    ) -> TrailClientResult<CommandLogFollow> {
        Err(unconfigured("No follow logs operation was configured."))
    }

    async fn sample_performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        Err(unconfigured("No sample performance operation was configured."))
    }

    async fn capture_accessibility_tree(
        &self,
        _device_id: &str,
        _detail: api::AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        Err(unconfigured("No capture accessibility tree operation was configured."))
    }

    async fn accessibility_hit_test(
        &self,
        _device_id: &str,
        _point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        Err(unconfigured("No accessibility hit test operation was configured."))
    }

    async fn read_accessibility_settings(
        &self,
        _device_id: &str,
        _mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        Err(unconfigured("No read accessibility settings operation was configured."))
    }

    async fn apply_accessibility_setting(
        &self,
        _device_id: &str,
        _key: api::AccessibilitySettingKey,
        _value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        Err(unconfigured("No apply accessibility setting operation was configured."))
    }

    async fn restore_accessibility_settings(
        &self,
        _device_id: &str,
        _settings: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        Err(unconfigured("No restore accessibility settings operation was configured."))
    }

    async fn restart_accessibility_service(
        &self,
        _device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        Err(unconfigured("No restart accessibility service operation was configured."))
    }

    async fn set_location(
        &self,
        _device_id: &str,
        _latitude: f64,
        _longitude: f64,
        _place: Option<LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        Err(unconfigured("No set location operation was configured."))
    }

    async fn clear_location(&self, _device_id: &str) -> TrailClientResult<LocationMutationResult> {
        Err(unconfigured("No clear location operation was configured."))
    }

    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        Err(unconfigured("No simulator profile catalog operation was configured."))
    }

    async fn remote_access(&self, _action: RemoteAccessAction) -> TrailClientResult<TrailRemoteAccessStatus> {
        Err(unconfigured("No remote access operation was configured."))
    }

    async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        Err(unconfigured("No network sharing operation was configured."))
    }

    async fn change_network_sharing(
        &self,
        _change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        Err(unconfigured("No change network sharing operation was configured."))
    }

    async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        Err(unconfigured("No start network sharing invitation operation was configured."))
    }

    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        Err(unconfigured("No web mirror operation was configured."))
    }

    async fn change_web_mirror(&self, _enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        Err(unconfigured("No change web mirror operation was configured."))
    }

    async fn simulator_profile(
        &self,
        _device_id: Option<&str>,
        _bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Err(unconfigured("No simulator profile operation was configured."))
    }

    async fn change_simulator_profile(
        &self,
        _change: TrailSimulatorProfileChange,
        _device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Err(unconfigured("No change simulator profile operation was configured."))
    }

    async fn measure_simulator_profile(
        &self,
        _device_id: &str,
        _top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        Err(unconfigured("No measure simulator profile operation was configured."))
    }

    async fn list_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unconfigured("No list app permissions operation was configured."))
    }

    async fn set_app_permission(
        &self,
        _device_id: &str,
        _bundle_id: &str,
        _kind: PermissionKind,
        _status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unconfigured("No set app permission operation was configured."))
    }

    async fn reset_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unconfigured("No reset app permissions operation was configured."))
    }

    async fn detect_biometric_prompt(&self, _device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        Err(unconfigured("No detect biometric prompt operation was configured."))
    }

    async fn biometric_enrollment(&self, _device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        Err(unconfigured("No biometric enrollment operation was configured."))
    }

    async fn set_biometric_enrollment(
        &self,
        _device_id: &str,
        _enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        Err(unconfigured("No set biometric enrollment operation was configured."))
    }

    async fn respond_to_biometric_prompt(
        &self,
        _device_id: &str,
        _outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        Err(unconfigured("No respond to biometric prompt operation was configured."))
    }

    async fn read_clipboard(&self, _device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        Err(unconfigured("No read clipboard operation was configured."))
    }

    async fn write_clipboard(&self, _device_id: &str, _text: &str) -> TrailClientResult<ClipboardWriteResult> {
        Err(unconfigured("No write clipboard operation was configured."))
    }

    async fn configure_network_proxy(
        &self,
        _device_id: &str,
        _configuration: NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        Err(unconfigured("No configure network proxy operation was configured."))
    }

    async fn clear_network_proxy(&self, _device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        Err(unconfigured("No clear network proxy operation was configured."))
    }

    async fn probe_network_proxy(
        &self,
        _device_id: &str,
        _traffic_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        Err(unconfigured("No probe network proxy operation was configured."))
    }

    async fn open_network_events(
        &self,
        _device_id: &str,
        _traffic_id: &str,
    ) -> TrailClientResult<CommandNetworkEventStream> {
        Err(unconfigured("No open network events operation was configured."))
    }

    async fn start_network_traffic(
        &self,
        _device_id: &str,
        _application_id: &str,
        _traffic_id: Option<&str>,
        _relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        Err(unconfigured("No start network traffic operation was configured."))
    }

    async fn network_traffic_state(&self, _device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Err(unconfigured("No network traffic state operation was configured."))
    }

    async fn react_native_status(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        Err(unconfigured("No react native status operation was configured."))
    }

    async fn reconnect_react_native(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        Err(unconfigured("No reconnect react native operation was configured."))
    }

    async fn stop_network_traffic(&self, _device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Err(unconfigured("No stop network traffic operation was configured."))
    }

    async fn microphone(&self, _device_id: &str) -> TrailClientResult<MicrophoneState> {
        Err(unconfigured("No microphone operation was configured."))
    }

    async fn set_microphone(
        &self,
        _device_id: &str,
        _selection: MicrophoneSelection,
    ) -> TrailClientResult<MicrophoneState> {
        Err(unconfigured("No set microphone operation was configured."))
    }

    async fn sound_output(&self, _device_id: &str) -> TrailClientResult<SoundOutputState> {
        Err(unconfigured("No sound output read operation was configured."))
    }

    async fn change_sound_output(
        &self,
        _device_id: &str,
        _change: SoundOutputChange,
    ) -> TrailClientResult<SoundOutputState> {
        Err(unconfigured("No sound output change operation was configured."))
    }

    async fn microphone_driver(&self) -> TrailClientResult<MicrophoneDriverState> {
        Err(unconfigured("No microphone driver operation was configured."))
    }

    async fn change_microphone_driver(
        &self,
        _action: MicrophoneDriverAction,
        _restart_simulators: bool,
    ) -> TrailClientResult<MicrophoneDriverState> {
        Err(unconfigured("No change microphone driver operation was configured."))
    }

    async fn describe_camera(&self, _device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        Err(unconfigured("No describe camera operation was configured."))
    }

    async fn set_camera_source(
        &self,
        _device_id: &str,
        _selection: CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        Err(unconfigured("No set camera source operation was configured."))
    }

    async fn confirm_camera_active(&self, _device_id: &str) -> TrailClientResult<CameraActivationConfirmationResult> {
        Err(unconfigured("No confirm camera active operation was configured."))
    }

    async fn clear_camera(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unconfigured("No clear camera operation was configured."))
    }

    async fn camera_runtime_health(&self, _device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        Err(unconfigured("No camera runtime health operation was configured."))
    }

    async fn host_cameras(&self, _device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        Err(unconfigured("No host cameras operation was configured."))
    }

    async fn restart_camera_runtime(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unconfigured("No restart camera runtime operation was configured."))
    }

    async fn release_camera_runtime(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unconfigured("No release camera runtime operation was configured."))
    }

    async fn capture_camera_preview(
        &self,
        _device_id: &str,
        _max_width: Option<i64>,
        _format: api::CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        Err(unconfigured("No capture camera preview operation was configured."))
    }

    async fn read_camera_codes(&self, _device_id: &str) -> TrailClientResult<CameraCodesResult> {
        Err(unconfigured("No read camera codes operation was configured."))
    }

    async fn open_session_hold(&self, _device_id: &str) -> TrailClientResult<CommandSessionHold> {
        Err(unconfigured("No open session hold operation was configured."))
    }

    async fn open_screen_stream(&self, _device_id: &str) -> TrailClientResult<CommandScreenStream> {
        Err(unconfigured("No open screen stream operation was configured."))
    }

    async fn screen_info(&self, _device_id: &str) -> TrailClientResult<ScreenInfo> {
        Err(unconfigured("No screen info operation was configured."))
    }

    async fn protected_screen(&self, _device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        Err(unconfigured("No protected screen operation was configured."))
    }

    async fn full_page_screenshot(
        &self,
        _device_id: &str,
        _request: trail_client_models::ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        Err(unconfigured("No full-page screenshot operation was configured."))
    }

    async fn capture_screen_image(&self, _device_id: &str) -> TrailClientResult<ScreenCapture> {
        Err(unconfigured("No capture screen image operation was configured."))
    }

    async fn capture_perception_snapshot(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<PerceptionSnapshot> {
        Err(unconfigured("No capture perception snapshot operation was configured."))
    }

    async fn capture_agent_perception_snapshot(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _layers: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        Err(unconfigured("No capture agent perception snapshot operation was configured."))
    }

    async fn perform_input(
        &self,
        _device_id: &str,
        _action: InputAction,
        _completion: InputCompletionPolicy,
        _scroll_into_view: bool,
        _expect_screen_reader: Option<api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        Err(unconfigured("No perform input operation was configured."))
    }

    async fn scroll(&self, _device_id: &str, _request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        Err(unconfigured("No scroll operation was configured."))
    }

    async fn wait_for_synchronization(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _completion: InputCompletionPolicy,
        _after: Option<ObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        Err(unconfigured("No wait for synchronization operation was configured."))
    }

    async fn wait_for_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        Err(unconfigured("No wait for element operation was configured."))
    }
}

#[async_trait]
pub trait ApplicationEnvironment: Send + Sync {
    async fn list(&self, _device_id: &str) -> TrailClientResult<ApplicationList> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn context(&self, _device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn select(&self, _device_id: &str, _application_id: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn install(&self, _device_id: &str, _bundle: &Path) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn uninstall(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn launch(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _options: ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn activate(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn terminate(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn reset(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn perform_notification(
        &self,
        _device_id: &str,
        _action: trail_client::NotificationAction,
    ) -> TrailClientResult<trail_client::NotificationReceipt> {
        Err(unconfigured("No notification operation was configured."))
    }

    async fn open_url(&self, _device_id: &str, _url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn icon(&self, _device_id: &str, _application_id: &str) -> TrailClientResult<ApplicationIconResult> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn clear_data(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn details(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _include_data_size: bool,
    ) -> TrailClientResult<ApplicationDetails> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn export(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _destination: &Path,
    ) -> TrailClientResult<ApplicationExport> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn microphone_presets(&self, _application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn save_microphone_preset(&self, _preset: MicrophonePreset) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn delete_microphone_preset(
        &self,
        _application_id: &str,
        _id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn saved_deep_links(&self, _application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn save_deep_link(
        &self,
        _application_id: &str,
        _name: &str,
        _url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }

    async fn delete_deep_link(
        &self,
        _application_id: &str,
        _link_id: &str,
    ) -> TrailClientResult<SavedDeepLinkDeletion> {
        Err(unconfigured("No Runtime Application operation was configured."))
    }
}

#[async_trait]
pub trait LocationEnvironment: Send + Sync {
    async fn current(&self, _device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn save_place(
        &self,
        _id: Option<Uuid>,
        _name: &str,
        _detail: Option<&str>,
        _coordinates: LocationCoordinates,
        _place_id: Option<&str>,
        _pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn set_place_pinned(&self, _id: Uuid, _pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn search(
        &self,
        _query: &str,
        _device_id: Option<&str>,
        _limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn delete_place(&self, _id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn start_trip(
        &self,
        _device_id: &str,
        _destination: LocationTripDestination,
        _mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn trip(&self, _device_id: &str) -> TrailClientResult<LocationTripStatus> {
        Err(unconfigured("No Location operation was configured."))
    }

    async fn control_trip(
        &self,
        _device_id: &str,
        _action: api::LocationTripControlAction,
        _mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        Err(unconfigured("No Location operation was configured."))
    }
}

#[async_trait]
pub trait NetworkEnvironment: Send + Sync {
    async fn flows(
        &self,
        _device_id: Option<&str>,
        _traffic_id: &str,
        _operation: api::NetworkFlowQueryOperation,
        _flow_id: Option<&str>,
        _limit: i64,
        _filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn body(
        &self,
        _traffic_id: &str,
        _flow_id: &str,
        _direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn har(&self, _traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn condition_state(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn apply_condition(
        &self,
        _traffic_id: &str,
        _condition: NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn clear_condition(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unconfigured("No Network operation was configured."))
    }

    async fn reconcile_condition(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unconfigured("No Network operation was configured."))
    }
}

#[async_trait]
pub trait ScreenReaderEnvironment: Send + Sync {
    async fn state(&self, _device_id: &str, _enabled: Option<bool>) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unconfigured("No state operation was configured."))
    }

    async fn command(
        &self,
        _device_id: &str,
        _command: api::ScreenReaderCommand,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        Err(unconfigured("No command operation was configured."))
    }

    async fn move_cursor(
        &self,
        _device_id: &str,
        _target: ScreenReaderCursorTarget,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        Err(unconfigured("No move cursor operation was configured."))
    }

    async fn read(
        &self,
        _device_id: &str,
        _kind: api::ScreenReaderReadKind,
        _after: Option<u64>,
    ) -> TrailClientResult<ScreenReaderReadResult> {
        Err(unconfigured("No read operation was configured."))
    }

    async fn set_speech_rate(&self, _device_id: &str, _rate: f64) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unconfigured("No set speech rate operation was configured."))
    }

    async fn set_caption_panel(&self, _device_id: &str, _visible: bool) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unconfigured("No set caption panel operation was configured."))
    }
}

#[async_trait]
pub trait RegionalEnvironment: Send + Sync {
    async fn read_regional(&self, _device_id: &str) -> TrailClientResult<RegionalSettingsResult> {
        Err(unconfigured("No read regional operation was configured."))
    }

    async fn change_regional(
        &self,
        _device_id: &str,
        _changes: RegionalChanges,
        _relaunch_arguments: &[String],
        _dry_run: bool,
    ) -> TrailClientResult<RegionalChangeResult> {
        Err(unconfigured("No change regional operation was configured."))
    }
}

#[async_trait]
pub trait DevicePairingEnvironment: Send + Sync {
    async fn start_pairing(
        &self,
        _method: api::PhysicalDevicePairingMethod,
        _code: Option<&str>,
        _address: Option<&str>,
    ) -> TrailClientResult<PhysicalDevicePairingTicket> {
        Err(unconfigured("No start pairing operation was configured."))
    }

    async fn read_pairing(&self, _id: &str) -> TrailClientResult<PhysicalDevicePairingTicket> {
        Err(unconfigured("No read pairing operation was configured."))
    }

    async fn cancel_pairing(&self, _id: &str) -> TrailClientResult<PhysicalDevicePairing> {
        Err(unconfigured("No cancel pairing operation was configured."))
    }

    async fn connect(&self, _address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unconfigured("No connect operation was configured."))
    }

    async fn disconnect(&self, _address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unconfigured("No disconnect operation was configured."))
    }

    async fn disconnect_device(&self, _device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unconfigured("No disconnect device operation was configured."))
    }

    async fn use_over_wifi(&self, _device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unconfigured("No use over wifi operation was configured."))
    }

    fn read_secret(&self, _prompt: &str) -> TrailClientResult<Option<String>> {
        Err(unconfigured("No read secret operation was configured."))
    }

    fn standard_input_is_tty(&self) -> TrailClientResult<bool> {
        Err(unconfigured("No standard input is tty operation was configured."))
    }

    fn standard_output_is_tty(&self) -> TrailClientResult<bool> {
        Err(unconfigured("No standard output is tty operation was configured."))
    }

    fn open_desktop_link(&self, _url: &str) -> TrailClientResult<()> {
        Err(unconfigured("No open desktop link operation was configured."))
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        Err(unconfigured("No restart adb server operation was configured."))
    }
}

#[async_trait]
pub trait ScenarioEnvironment: Send + Sync {
    async fn validate_scenario(&self, _source: &str, _file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        Err(unconfigured("No scenario operation was configured."))
    }

    async fn start_scenario(
        &self,
        _device_id: &str,
        _source: &str,
        _file_name: &str,
        _variables: &BTreeMap<String, String>,
        _evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        Err(unconfigured("No scenario operation was configured."))
    }

    async fn follow_scenario(
        &self,
        _device_id: &str,
        _run_id: &str,
        _progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unconfigured("No scenario operation was configured."))
    }

    async fn read_scenario(&self, _selector: TrailScenarioRunSelector) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unconfigured("No scenario operation was configured."))
    }

    async fn cancel_scenario(&self, _selector: TrailScenarioRunSelector) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unconfigured("No scenario operation was configured."))
    }

    async fn scenario_schema(&self) -> TrailClientResult<Vec<u8>> {
        Err(unconfigured("No scenario operation was configured."))
    }
}

#[async_trait]
pub trait BatchEnvironment: Send + Sync {
    async fn run_batch(
        &self,
        _device_id: &str,
        _steps: &[TrailActionBatchStep],
        _secrets: &BTreeMap<String, String>,
        _batch_id: &str,
    ) -> TrailClientResult<TrailActionBatchResult> {
        Err(unconfigured("No batch operation was configured."))
    }

    async fn read_batch(&self, _batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        Err(unconfigured("No batch operation was configured."))
    }

    async fn cancel_batch(&self, _batch_id: &str) -> TrailClientResult<TrailActionBatchResult> {
        Err(unconfigured("No batch operation was configured."))
    }

    async fn assert_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: u64,
    ) -> TrailClientResult<TrailElementAssertion> {
        Err(unconfigured("No batch operation was configured."))
    }
}

#[async_trait]
pub trait UpdateEnvironment: Send + Sync {
    fn installed_version(&self) -> TrailClientResult<TrailProductVersion> {
        Err(unconfigured("No installed version operation was configured."))
    }

    async fn check_for_update(&self) -> TrailClientResult<UpdateStatus> {
        Err(unconfigured("No check for update operation was configured."))
    }

    fn request_install(&self, _application: &Path) -> TrailClientResult<()> {
        Err(unconfigured("No request install operation was configured."))
    }
}

/// The daemon's observation channel, one stream per topic. The client behind it reconnects and
/// resubscribes by itself.
#[allow(clippy::too_many_arguments, reason = "each parameter is one the client operation takes")]
#[async_trait]
pub trait ObservationEnvironment: Send + Sync {
    fn instances(&self) -> Events<TrailObserved<api::AppInstancesResponse>> {
        unobserved()
    }

    fn devices(&self) -> Events<TrailObserved<api::DeviceListResponse>> {
        unobserved()
    }

    fn sessions(&self) -> Events<TrailObserved<api::ObserveSessionsValue>> {
        unobserved()
    }

    fn application_context(&self, _device_id: &str) -> Events<TrailObserved<api::ApplicationContextResponse>> {
        unobserved()
    }

    fn crashes(&self) -> Events<TrailObserved<api::ObserveCrashesEvent>> {
        unobserved()
    }

    fn captures(&self) -> Events<TrailObserved<api::CaptureListResponse>> {
        unobserved()
    }

    fn device_art(&self) -> Events<TrailObserved<api::ObserveDeviceArtValue>> {
        unobserved()
    }

    fn command_link(&self) -> Events<TrailObserved<api::ObserveCommandLinkValue>> {
        unobserved()
    }

    fn device_pairings(&self) -> Events<TrailObserved<api::PhysicalDevicePairingsResponse>> {
        unobserved()
    }

    fn adb_local_network_blocked(&self) -> Events<TrailObserved<bool>> {
        unobserved()
    }

    fn adb_server_restart_offered(&self) -> Events<TrailObserved<bool>> {
        unobserved()
    }

    fn host_readiness(&self) -> Events<TrailObserved<api::HostReadinessResponse>> {
        unobserved()
    }

    fn physical_device_preferences(&self) -> Events<TrailObserved<api::PhysicalDevicePreferencesResponse>> {
        unobserved()
    }

    fn device_drivers(&self, _device_id: &str) -> Events<TrailObserved<api::DeviceDriversResponse>> {
        unobserved()
    }

    fn scenario_run(&self, _device_id: &str) -> Events<TrailObserved<api::ScenarioRunResponse>> {
        unobserved()
    }

    fn quit_settings(&self) -> Events<TrailObserved<api::QuitSettingsResponse>> {
        unobserved()
    }

    fn capture_settings(&self) -> Events<TrailObserved<api::CaptureSettings>> {
        unobserved()
    }

    fn platform_setup(&self) -> Events<TrailObserved<api::PlatformSetupResponse>> {
        unobserved()
    }

    fn toolsets(&self) -> Events<TrailObserved<api::ToolsetsResponse>> {
        unobserved()
    }

    fn network_sharing(&self) -> Events<TrailObserved<api::NetworkSharingStatus>> {
        unobserved()
    }

    fn web_mirror(&self) -> Events<TrailObserved<api::WebMirrorStatus>> {
        unobserved()
    }

    fn microphone(&self, _device_id: &str) -> Events<TrailObserved<api::MicrophoneState>> {
        unobserved()
    }

    fn microphone_presets(&self, _application_id: &str) -> Events<TrailObserved<api::MicrophonePresetCollection>> {
        unobserved()
    }

    fn microphone_input_level(&self, _input: Option<&str>) -> Events<TrailObserved<api::MicrophoneInputLevel>> {
        unobserved()
    }

    fn sound_output(&self, _device_id: &str) -> Events<TrailObserved<api::SoundOutputState>> {
        unobserved()
    }

    fn microphone_driver(&self) -> Events<TrailObserved<api::MicrophoneDriverState>> {
        unobserved()
    }

    fn camera(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::CameraRuntimeHealthResponse>>> {
        unobserved()
    }

    fn location_trip(&self, _device_id: &str) -> Events<TrailObserved<api::LocationTripStatusResponse>> {
        unobserved()
    }

    fn location_trip_path(&self, _device_id: &str) -> Events<TrailObserved<api::LocationTripPathResponse>> {
        unobserved()
    }

    fn location(&self, _device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::LocationReadbackResponse>>> {
        unobserved()
    }

    fn location_places(&self) -> Events<TrailObserved<api::LocationPlacesResponse>> {
        unobserved()
    }

    fn deep_links(&self, _application_id: &str) -> Events<TrailObserved<api::SavedDeepLinkCollectionResponse>> {
        unobserved()
    }

    fn app_data_sources(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataSourcesResponse>>> {
        unobserved()
    }

    fn app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataContentResponse>>> {
        unobserved()
    }

    fn app_data_table(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
        _table: &str,
        _offset: u64,
        _limit: Option<u64>,
        _include_internal: bool,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppDataTableResponse>>> {
        unobserved()
    }

    fn permissions(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppPermissionsResponse>>> {
        unobserved()
    }

    fn perception(
        &self,
        _device_id: &str,
        _application_id: &str,
        _interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerceptionSnapshotResponse>>> {
        unobserved()
    }

    fn accessibility_tree(
        &self,
        _device_id: &str,
        _detail: api::AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[api::AccessibilityTreeLayer],
        _interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilityTreeResponse>>> {
        unobserved()
    }

    fn device_fold(&self, _device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::DeviceFoldResponse>>> {
        unobserved()
    }

    fn device_rotation_lock(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::DeviceRotationLockResponse>>> {
        unobserved()
    }

    fn screen_gate(&self, _device_id: &str) -> Events<TrailObserved<ScreenGate>> {
        unobserved()
    }

    fn protected_screen(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ProtectedScreenResponse>>> {
        unobserved()
    }

    fn device_lock(&self, _device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::SessionProbeResponse>>> {
        unobserved()
    }

    fn biometric_prompt(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::BiometricPromptResponse>>> {
        unobserved()
    }

    fn screen_reader(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenReaderStateResponse>>> {
        unobserved()
    }

    fn screen_reader_cursor(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenReaderReadResponse>>> {
        unobserved()
    }

    fn screen_reader_speech(&self, _device_id: &str) -> Events<TrailObserved<api::ScreenReaderUtterance>> {
        unobserved()
    }

    fn performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<u32>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerformanceSampleResponse>>> {
        unobserved()
    }

    fn simulator_services(
        &self,
        _device_id: &str,
        _bundle_id: Option<&str>,
    ) -> Events<TrailObserved<TrailObservedReading<api::SimulatorProfileResponse>>> {
        unobserved()
    }

    fn accessibility_settings(
        &self,
        _device_id: &str,
        _mode: api::AccessibilitySettingsReadMode,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilitySettingsResponse>>> {
        unobserved()
    }

    fn react_native(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ReactNativeStatusResponse>>> {
        unobserved()
    }

    fn network_traffic(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::NetworkTrafficStateResponse>>> {
        unobserved()
    }

    fn biometric_enrollment(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::BiometricEnrollmentResponse>>> {
        unobserved()
    }

    fn applications(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ApplicationListResponse>>> {
        unobserved()
    }

    fn regional(&self, _device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::RegionalSettingsResponse>>> {
        unobserved()
    }

    fn network_condition(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::NetworkConditionStateResponse>>> {
        unobserved()
    }

    fn host_cameras(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::HostCameraCatalogResponse>>> {
        unobserved()
    }

    fn screen_geometry(
        &self,
        _device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenInfoResponse>>> {
        unobserved()
    }
}
