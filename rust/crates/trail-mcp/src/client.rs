//! What the tools ask of Trail: one method per operation of the daemon client, with its models. Every
//! method has a body, so a double answers only what its test exercises; the rest says it is
//! unavailable, as the client of another process would.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use futures_util::stream::BoxStream;
use tokio::time::Instant;
use trail_api as api;
use trail_client::installation::{Notice, TrailCommandLink, TrailCommandLinkAction, TrailCommandLinkReport};
use trail_client::{
    InputOptions, ScreenGate, ScreenStream, ScreenStreamOpened, TrailActionBatchStep, TrailClient, TrailClientError,
    TrailClientErrorCode, TrailClientResult, TrailObservationTopic, TrailObserved, TrailObservedReading,
    TrailRemoteAccessAction,
};
use trail_client_models::*;
use trail_support_export::DiagnosticsExport;
use uuid::Uuid;

/// One observation topic, as the client follows it.
pub type Observations<V> = BoxStream<'static, TrailClientResult<TrailObserved<V>>>;

fn unavailable() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "This operation is unavailable here.")
}

fn unavailable_observation<V: Send + 'static>() -> Observations<V> {
    let error = TrailClientError::new(
        TrailClientErrorCode::CapabilityUnavailable,
        "The observation channel is unavailable here.",
    );
    futures_util::stream::once(async move { Err(error) }).boxed()
}

/// A screen stream opened for a probe.
#[async_trait]
pub trait ScreenStreamHandle: Send + Sync {
    fn opened(&self) -> ScreenStreamOpened;
    async fn close(&self) -> TrailClientResult<()>;
}

#[async_trait]
impl ScreenStreamHandle for ScreenStream {
    fn opened(&self) -> ScreenStreamOpened {
        self.opened.clone()
    }

    async fn close(&self) -> TrailClientResult<()> {
        ScreenStream::close(self).await
    }
}

// Some operations take more inputs than clippy likes.
#[allow(clippy::too_many_arguments)]
#[async_trait]
pub trait TrailMcpClient: Send + Sync {
    fn device_session_id(&self) -> Option<String> {
        None
    }

    fn take_daemon_notice(&self) -> Option<Notice> {
        None
    }

    async fn export_diagnostics(
        &self,
        _destination: Option<&Path>,
        _note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        Err(unavailable())
    }

    async fn accessibility_settings(
        &self,
        _device_id: &str,
        _mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        Err(unavailable())
    }

    async fn perform_remote_access(
        &self,
        _action: TrailRemoteAccessAction,
    ) -> TrailClientResult<TrailRemoteAccessStatus> {
        Err(unavailable())
    }

    async fn marking_pending_requests_shown(&self, status: TrailRemoteAccessStatus) -> TrailRemoteAccessStatus {
        status
    }

    async fn application_icon_image(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ApplicationIconResult> {
        Err(unavailable())
    }

    fn command_link_report(&self) -> TrailClientResult<TrailCommandLinkReport> {
        Err(unavailable())
    }

    fn change_command_link(&self, _action: TrailCommandLinkAction) -> TrailClientResult<TrailCommandLinkReport> {
        Err(unavailable())
    }

    /// The agent projection of the screen; `include` adds the layers its lean default leaves out.
    async fn capture_agent_perception_snapshot(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        Err(unavailable())
    }

    /// An input whose receipt carries the agent's compact projection of the resulting screen.
    async fn perform_agent_input(
        &self,
        _device_id: &str,
        _action: &InputAction,
        _options: InputOptions,
    ) -> TrailClientResult<ActionReceipt> {
        Err(unavailable())
    }

    async fn wait_for_agent_synchronization(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _policy: &InputCompletionPolicy,
        _baseline: Option<&ObservationReference>,
        _visual_baseline: Option<&VisualObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        Err(unavailable())
    }

    async fn open_screen_stream_probe(&self, _device_id: &str) -> TrailClientResult<Box<dyn ScreenStreamHandle>> {
        Err(unavailable())
    }

    /// Starts the capture; with `relaunch`, an app that must start again to be captured is relaunched.
    async fn start_network_traffic(
        &self,
        _device_id: &str,
        _application_id: &str,
        _traffic_id: Option<&str>,
        _relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        Err(unavailable())
    }

    async fn device_control(&self, _device_id: &str) -> TrailClientResult<api::DeviceControlResponse> {
        Err(unavailable())
    }

    async fn release_device_control(&self, _device_id: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        Err(unavailable())
    }

    async fn daemon_health(&self) -> TrailClientResult<Option<trail_api::HealthResponse>> {
        Err(unavailable())
    }

    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        Err(unavailable())
    }

    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        Err(unavailable())
    }

    async fn change_quit_settings(
        &self,
        _keep_in_menu_bar: Option<bool>,
        _devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        Err(unavailable())
    }

    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        Err(unavailable())
    }

    async fn change_capture_settings(
        &self,
        _records_device_sound: Option<bool>,
        _sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        Err(unavailable())
    }

    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Err(unavailable())
    }

    async fn start_platform_setup(&self, _start: TrailPlatformSetupStart) -> TrailClientResult<TrailPlatformSetupJob> {
        Err(unavailable())
    }

    async fn remove_platform_component(
        &self,
        _platform: DevicePlatform,
        _component: String,
        _confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        Err(unavailable())
    }

    async fn platform_setup_license(
        &self,
        _platform: api::DevicePlatform,
        _id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        Err(unavailable())
    }

    async fn cancel_platform_setup(
        &self,
        _platform: api::DevicePlatform,
        _component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        Err(unavailable())
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Err(unavailable())
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        Err(unavailable())
    }

    async fn set_toolsets(&self, _enabled: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        Err(unavailable())
    }

    async fn instances(&self) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        Err(unavailable())
    }

    async fn instance(&self, _device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        Err(unavailable())
    }

    async fn open_instance(
        &self,
        _build: &str,
        _options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        Err(unavailable())
    }

    async fn discard_instance(&self, _device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        Err(unavailable())
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Err(unavailable())
    }

    async fn start_device(&self, _device_id: &str, _cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        Err(unavailable())
    }

    async fn stop_device(&self, _device_id: &str) -> TrailClientResult<DeviceStopReceipt> {
        Err(unavailable())
    }

    async fn restart_device(&self, _device_id: &str) -> TrailClientResult<DeviceRestartReceipt> {
        Err(unavailable())
    }

    async fn resolve_device_model(&self, _device_id: &str) -> TrailClientResult<DeviceModelDescriptor> {
        Err(unavailable())
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        Err(unavailable())
    }

    fn observe_devices(&self) -> Observations<api::DeviceListResponse> {
        unavailable_observation()
    }

    fn observe_sessions(&self) -> Observations<api::ObserveSessionsValue> {
        unavailable_observation()
    }

    fn observe_toolsets(&self) -> Observations<api::ToolsetsResponse> {
        unavailable_observation()
    }

    fn observe_application_context(&self, _device_id: &str) -> Observations<api::ApplicationContextResponse> {
        unavailable_observation()
    }

    fn observe_app_permissions(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Observations<TrailObservedReading<api::AppPermissionsResponse>> {
        unavailable_observation()
    }

    fn observe_camera(&self, _device_id: &str) -> Observations<TrailObservedReading<api::CameraRuntimeHealthResponse>> {
        unavailable_observation()
    }

    fn observe_microphone(&self, _device_id: &str) -> Observations<api::MicrophoneState> {
        unavailable_observation()
    }

    /// Where one device plays on the Mac (`soundOutput` topic).
    fn observe_sound_output(&self, _device_id: &str) -> Observations<api::SoundOutputState> {
        unavailable_observation()
    }

    fn observe_location_trip(&self, _device_id: &str) -> Observations<api::LocationTripStatusResponse> {
        unavailable_observation()
    }

    fn observe_location_trip_path(&self, _device_id: &str) -> Observations<api::LocationTripPathResponse> {
        unavailable_observation()
    }

    fn observe_device_drivers(&self, _device_id: &str) -> Observations<api::DeviceDriversResponse> {
        unavailable_observation()
    }

    fn observe_screen_reader(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderStateResponse>> {
        unavailable_observation()
    }

    fn observe_screen_reader_cursor(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderReadResponse>> {
        unavailable_observation()
    }

    fn observe_network_condition(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkConditionStateResponse>> {
        unavailable_observation()
    }

    fn observe_host_cameras(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::HostCameraCatalogResponse>> {
        unavailable_observation()
    }

    fn observe_screen_geometry(&self, _device_id: &str) -> Observations<TrailObservedReading<api::ScreenInfoResponse>> {
        unavailable_observation()
    }

    fn observe_location(&self, _device_id: &str) -> Observations<TrailObservedReading<api::LocationReadbackResponse>> {
        unavailable_observation()
    }

    fn observe_location_places(&self) -> Observations<api::LocationPlacesResponse> {
        unavailable_observation()
    }

    fn observe_microphone_presets(&self, _application_id: &str) -> Observations<api::MicrophonePresetCollection> {
        unavailable_observation()
    }

    fn observe_deep_links(&self, _application_id: &str) -> Observations<api::SavedDeepLinkCollectionResponse> {
        unavailable_observation()
    }

    fn observe_app_data_sources(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Observations<TrailObservedReading<api::AppDataSourcesResponse>> {
        unavailable_observation()
    }

    fn observe_app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> Observations<TrailObservedReading<api::AppDataContentResponse>> {
        unavailable_observation()
    }

    fn observe_app_data_table(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
        _table: &str,
        _offset: u64,
        _limit: Option<u64>,
        _include_internal: bool,
    ) -> Observations<TrailObservedReading<api::AppDataTableResponse>> {
        unavailable_observation()
    }

    fn observe_perception(
        &self,
        _device_id: &str,
        _application_id: &str,
        _interval_milliseconds: Option<u64>,
    ) -> Observations<TrailObservedReading<api::PerceptionSnapshotResponse>> {
        unavailable_observation()
    }

    fn observe_accessibility_tree(
        &self,
        _device_id: &str,
        _detail: api::AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[api::AccessibilityTreeLayer],
        _interval_milliseconds: Option<u64>,
    ) -> Observations<TrailObservedReading<api::AccessibilityTreeResponse>> {
        unavailable_observation()
    }

    fn observe_screen_gate(&self, _device_id: &str) -> Observations<ScreenGate> {
        unavailable_observation()
    }

    fn observe_fold(&self, _device_id: &str) -> Observations<TrailObservedReading<api::DeviceFoldResponse>> {
        unavailable_observation()
    }

    fn observe_performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<u32>,
    ) -> Observations<TrailObservedReading<api::PerformanceSampleResponse>> {
        unavailable_observation()
    }

    fn observe_simulator_services(
        &self,
        _device_id: &str,
        _bundle_id: Option<&str>,
    ) -> Observations<TrailObservedReading<api::SimulatorProfileResponse>> {
        unavailable_observation()
    }

    fn observe_accessibility_settings(
        &self,
        _device_id: &str,
        _mode: api::AccessibilitySettingsReadMode,
    ) -> Observations<TrailObservedReading<api::AccessibilitySettingsResponse>> {
        unavailable_observation()
    }

    fn observe_react_native(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> Observations<TrailObservedReading<api::ReactNativeStatusResponse>> {
        unavailable_observation()
    }

    fn observe_network_traffic(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkTrafficStateResponse>> {
        unavailable_observation()
    }

    fn observe_biometric_enrollment(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::BiometricEnrollmentResponse>> {
        unavailable_observation()
    }

    fn observe_applications(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::ApplicationListResponse>> {
        unavailable_observation()
    }

    fn observe_regional(&self, _device_id: &str) -> Observations<TrailObservedReading<api::RegionalSettingsResponse>> {
        unavailable_observation()
    }

    fn observe_rotation_lock(
        &self,
        _device_id: &str,
    ) -> Observations<TrailObservedReading<api::DeviceRotationLockResponse>> {
        unavailable_observation()
    }

    fn observe_captures(&self) -> Observations<api::CaptureListResponse> {
        unavailable_observation()
    }

    fn observe_command_link(&self) -> Observations<api::ObserveCommandLinkValue> {
        unavailable_observation()
    }

    async fn probe_session(&self, _device_id: &str) -> TrailClientResult<SessionProbeResult> {
        Err(unavailable())
    }

    async fn screen_info(&self, _device_id: &str) -> TrailClientResult<ScreenInfo> {
        Err(unavailable())
    }

    async fn full_page_screenshot(
        &self,
        _device_id: &str,
        _request: trail_client_models::ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        Err(unavailable())
    }

    async fn capture_screen_image(&self, _device_id: &str) -> TrailClientResult<ScreenCapture> {
        Err(unavailable())
    }

    async fn protected_screen_result(&self, _device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        Err(unavailable())
    }

    async fn prepare_device(&self, _device_id: &str) -> TrailClientResult<DevicePrepareReceipt> {
        Err(unavailable())
    }

    async fn forget_device(&self, _device_id: &str) -> TrailClientResult<DeviceForgetReceipt> {
        Err(unavailable())
    }

    async fn delete_device(&self, _device_id: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        Err(unavailable())
    }

    async fn use_device(&self, _device_id: &str) -> TrailClientResult<DeviceUseReceipt> {
        Err(unavailable())
    }

    async fn release_device(&self, _device_id: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        Err(unavailable())
    }

    async fn take_over_device(&self, _device_id: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        Err(unavailable())
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        Err(unavailable())
    }

    async fn set_physical_device_preferences(
        &self,
        _preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        Err(unavailable())
    }

    async fn screen_reader_state(
        &self,
        _device_id: &str,
        _enabled: Option<bool>,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unavailable())
    }

    async fn set_screen_reader_speech_rate(
        &self,
        _device_id: &str,
        _value: f64,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unavailable())
    }

    async fn set_screen_reader_caption_panel(
        &self,
        _device_id: &str,
        _shown: bool,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        Err(unavailable())
    }

    async fn regional_settings(&self, _device_id: &str) -> TrailClientResult<RegionalSettingsResult> {
        Err(unavailable())
    }

    async fn apply_regional_changes(
        &self,
        _device_id: &str,
        _changes: &RegionalChanges,
        _relaunch_arguments: &[String],
    ) -> TrailClientResult<RegionalChangeResult> {
        Err(unavailable())
    }

    async fn preview_regional_changes(
        &self,
        _device_id: &str,
        _changes: &RegionalChanges,
    ) -> TrailClientResult<RegionalChangeResult> {
        Err(unavailable())
    }

    async fn perform_screen_reader_command(
        &self,
        _device_id: &str,
        _command: api::ScreenReaderCommand,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        Err(unavailable())
    }

    async fn move_screen_reader_cursor(
        &self,
        _device_id: &str,
        _target: &ScreenReaderCursorTarget,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        Err(unavailable())
    }

    async fn read_screen_reader(
        &self,
        _device_id: &str,
        _read: api::ScreenReaderReadKind,
        _since: Option<u64>,
    ) -> TrailClientResult<ScreenReaderReadResult> {
        Err(unavailable())
    }

    async fn scroll_agent(&self, _device_id: &str, _request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        Err(unavailable())
    }

    async fn wait_for_agent_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        Err(unavailable())
    }

    async fn run_action_batch(
        &self,
        _device_id: &str,
        _steps: &[TrailActionBatchStep],
        _secrets: &BTreeMap<String, String>,
        _batch_id: &str,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailActionBatchResult> {
        Err(unavailable())
    }

    async fn read_action_batch(&self, _batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        Err(unavailable())
    }

    async fn assert_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: &ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: Option<u64>,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailElementAssertion> {
        Err(unavailable())
    }

    async fn tool_capabilities(&self, _device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        Err(unavailable())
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
        Err(unavailable())
    }

    async fn export_log_archive(
        &self,
        _device_id: &str,
        _lookback_seconds: Option<i64>,
        _destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        Err(unavailable())
    }

    async fn sample_performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        Err(unavailable())
    }

    async fn list_app_data_sources(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        Err(unavailable())
    }

    async fn read_app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        Err(unavailable())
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
        Err(unavailable())
    }

    async fn capture_accessibility_tree(
        &self,
        _device_id: &str,
        _detail: api::AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        Err(unavailable())
    }

    async fn accessibility_hit_test(
        &self,
        _device_id: &str,
        _point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        Err(unavailable())
    }

    async fn apply_accessibility_setting(
        &self,
        _device_id: &str,
        _key: api::AccessibilitySettingKey,
        _value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        Err(unavailable())
    }

    async fn restore_accessibility_settings(
        &self,
        _device_id: &str,
        _settings: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        Err(unavailable())
    }

    async fn restart_accessibility_service(
        &self,
        _device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        Err(unavailable())
    }

    async fn set_location(
        &self,
        _device_id: &str,
        _latitude: f64,
        _longitude: f64,
        _place: Option<&LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        Err(unavailable())
    }

    async fn clear_location(&self, _device_id: &str) -> TrailClientResult<LocationMutationResult> {
        Err(unavailable())
    }

    async fn current_location(&self, _device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        Err(unavailable())
    }

    async fn location_places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unavailable())
    }

    async fn save_location_place(
        &self,
        _id: Option<Uuid>,
        _name: &str,
        _detail: Option<&str>,
        _coordinates: LocationCoordinates,
        _place_id: Option<&str>,
        _pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unavailable())
    }

    async fn set_location_place_pinned(&self, _id: Uuid, _pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unavailable())
    }

    async fn search_location_places(
        &self,
        _query: &str,
        _device_id: Option<&str>,
        _limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        Err(unavailable())
    }

    async fn delete_location_place(&self, _id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        Err(unavailable())
    }

    async fn start_location_trip(
        &self,
        _device_id: &str,
        _destination: &LocationTripDestination,
        _mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        Err(unavailable())
    }

    async fn location_trip(&self, _device_id: &str) -> TrailClientResult<LocationTripStatus> {
        Err(unavailable())
    }

    async fn control_location_trip(
        &self,
        _device_id: &str,
        _action: api::LocationTripControlAction,
        _mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        Err(unavailable())
    }

    async fn device_fold(&self, _device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        Err(unavailable())
    }

    async fn change_device_fold(
        &self,
        _device_id: &str,
        _target: DeviceFoldTarget,
        _orientation: Option<api::DevicePhysicalOrientation>,
        _sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        Err(unavailable())
    }

    async fn change_device_orientation(
        &self,
        _device_id: &str,
        _orientation: api::DevicePhysicalOrientation,
    ) -> TrailClientResult<DeviceOrientationChangeResult> {
        Err(unavailable())
    }

    async fn device_rotation_lock(&self, _device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        Err(unavailable())
    }

    async fn set_device_rotation_lock(
        &self,
        _device_id: &str,
        _automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        Err(unavailable())
    }

    async fn start_physical_device_pairing(
        &self,
        _platform: api::DevicePlatform,
        _method: api::PhysicalDevicePairingMethod,
        _code: Option<&str>,
        _address: Option<&str>,
    ) -> TrailClientResult<PhysicalDevicePairingTicket> {
        Err(unavailable())
    }

    async fn physical_device_pairing(&self, _id: &str) -> TrailClientResult<PhysicalDevicePairingTicket> {
        Err(unavailable())
    }

    async fn cancel_physical_device_pairing(&self, _id: &str) -> TrailClientResult<PhysicalDevicePairing> {
        Err(unavailable())
    }

    async fn connect_physical_device(
        &self,
        _platform: api::DevicePlatform,
        _address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unavailable())
    }

    async fn disconnect_physical_device(
        &self,
        _platform: api::DevicePlatform,
        _address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unavailable())
    }

    async fn disconnect_device_wifi(&self, _device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unavailable())
    }

    async fn use_device_over_wifi(&self, _device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        Err(unavailable())
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        Err(unavailable())
    }

    fn observe_device_pairings(&self) -> Observations<api::PhysicalDevicePairingsResponse> {
        unavailable_observation()
    }

    async fn present_device(&self, _device_id: &str) -> TrailClientResult<DevicePresentationResult> {
        Err(unavailable())
    }

    async fn diagnose_device_frame(&self, _device_id: &str) -> TrailClientResult<DeviceShellFrameDiagnosisReport> {
        Err(unavailable())
    }

    async fn repair_device_frame(
        &self,
        _device_id: &str,
        _confirm: bool,
    ) -> TrailClientResult<DeviceShellFrameRepairReport> {
        Err(unavailable())
    }

    async fn start_capture(
        &self,
        _device_id: &str,
        _kind: api::CaptureKind,
        _application_id: Option<&str>,
        _device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        Err(unavailable())
    }

    async fn stop_capture(&self, _capture_id: &str) -> TrailClientResult<CaptureResult> {
        Err(unavailable())
    }

    async fn list_captures(
        &self,
        _device_id: Option<&str>,
        _kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        Err(unavailable())
    }

    async fn export_capture(
        &self,
        _reference: &CaptureReference,
        _options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        Err(unavailable())
    }

    async fn read_capture(&self, _reference: &CaptureReference) -> TrailClientResult<CaptureResult> {
        Err(unavailable())
    }

    async fn import_capture(&self, _path: &str) -> TrailClientResult<CaptureImportResult> {
        Err(unavailable())
    }

    async fn delete_captures(&self, _capture_ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        Err(unavailable())
    }

    async fn list_crashes(&self, _query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        Err(unavailable())
    }

    async fn read_crash(
        &self,
        _reference: &str,
        _detail: api::CrashDetail,
        _wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        Err(unavailable())
    }

    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        Err(unavailable())
    }

    async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        Err(unavailable())
    }

    async fn change_network_sharing(
        &self,
        _change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        Err(unavailable())
    }

    async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        Err(unavailable())
    }

    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        Err(unavailable())
    }

    async fn change_web_mirror(&self, _enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        Err(unavailable())
    }

    async fn simulator_profile(
        &self,
        _device_id: Option<&str>,
        _bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Err(unavailable())
    }

    async fn change_simulator_profile(
        &self,
        _change: TrailSimulatorProfileChange,
        _device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Err(unavailable())
    }

    async fn measure_simulator_profile(
        &self,
        _device_id: &str,
        _top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        Err(unavailable())
    }

    async fn list_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unavailable())
    }

    async fn set_app_permission(
        &self,
        _device_id: &str,
        _bundle_id: &str,
        _kind: PermissionKind,
        _status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unavailable())
    }

    async fn reset_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        Err(unavailable())
    }

    async fn detect_biometric_prompt(&self, _device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        Err(unavailable())
    }

    async fn biometric_enrollment(&self, _device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        Err(unavailable())
    }

    async fn set_biometric_enrollment(
        &self,
        _device_id: &str,
        _enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        Err(unavailable())
    }

    async fn respond_to_biometric_prompt(
        &self,
        _device_id: &str,
        _outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        Err(unavailable())
    }

    async fn read_clipboard(&self, _device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        Err(unavailable())
    }

    async fn validate_scenario(&self, _source: &str, _file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        Err(unavailable())
    }

    async fn start_scenario_run(
        &self,
        _device_id: &str,
        _source: &str,
        _file_name: &str,
        _environment: &BTreeMap<String, String>,
        _evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        Err(unavailable())
    }

    async fn read_scenario_run(
        &self,
        _selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unavailable())
    }

    async fn cancel_scenario_run(
        &self,
        _selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unavailable())
    }

    async fn scenario_schema(&self) -> TrailClientResult<Vec<u8>> {
        Err(unavailable())
    }

    async fn follow_scenario_run(
        &self,
        _device_id: &str,
        _run_id: &str,
        _deadline: Option<Instant>,
        _progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        Err(unavailable())
    }

    async fn write_clipboard(&self, _device_id: &str, _text: &str) -> TrailClientResult<ClipboardWriteResult> {
        Err(unavailable())
    }

    async fn configure_network_proxy(
        &self,
        _device_id: &str,
        _configuration: &NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        Err(unavailable())
    }

    async fn clear_network_proxy(&self, _device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        Err(unavailable())
    }

    async fn probe_network_proxy(
        &self,
        _device_id: &str,
        _traffic_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        Err(unavailable())
    }

    async fn network_traffic_state(&self, _device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Err(unavailable())
    }

    async fn react_native_status(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        Err(unavailable())
    }

    async fn reconnect_react_native(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        Err(unavailable())
    }

    async fn stop_network_traffic(&self, _device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Err(unavailable())
    }

    async fn read_network_flow_body(
        &self,
        _traffic_id: &str,
        _flow_id: &str,
        _direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        Err(unavailable())
    }

    async fn export_network_har(&self, _traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        Err(unavailable())
    }

    async fn network_condition_state(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unavailable())
    }

    async fn apply_network_condition(
        &self,
        _traffic_id: &str,
        _condition: &NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        Err(unavailable())
    }

    async fn clear_network_condition(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unavailable())
    }

    async fn reconcile_network_condition(&self, _traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        Err(unavailable())
    }

    async fn query_network_flows(
        &self,
        _device_id: Option<&str>,
        _traffic_id: &str,
        _operation: api::NetworkFlowQueryOperation,
        _flow_id: Option<&str>,
        _limit: i64,
        _filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        Err(unavailable())
    }

    async fn microphone(&self, _device_id: &str) -> TrailClientResult<MicrophoneState> {
        Err(unavailable())
    }

    async fn set_microphone(
        &self,
        _selection: &MicrophoneSelection,
        _device_id: &str,
    ) -> TrailClientResult<MicrophoneState> {
        Err(unavailable())
    }

    async fn sound_output(&self, _device_id: &str) -> TrailClientResult<SoundOutputState> {
        Err(unavailable())
    }

    async fn change_sound_output(
        &self,
        _change: &SoundOutputChange,
        _device_id: &str,
    ) -> TrailClientResult<SoundOutputState> {
        Err(unavailable())
    }

    async fn describe_camera(&self, _device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        Err(unavailable())
    }

    async fn set_camera_source(
        &self,
        _device_id: &str,
        _selection: &CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        Err(unavailable())
    }

    async fn clear_camera(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unavailable())
    }

    async fn camera_runtime_health(&self, _device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        Err(unavailable())
    }

    async fn restart_camera_runtime(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unavailable())
    }

    async fn release_camera_runtime(&self, _device_id: &str) -> TrailClientResult<CameraMutationResult> {
        Err(unavailable())
    }

    async fn confirm_camera_active(&self, _device_id: &str) -> TrailClientResult<CameraActivationConfirmationResult> {
        Err(unavailable())
    }

    async fn capture_camera_preview(
        &self,
        _device_id: &str,
        _max_width: Option<i64>,
        _format: CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        Err(unavailable())
    }

    async fn read_camera_codes(&self, _device_id: &str) -> TrailClientResult<CameraCodesResult> {
        Err(unavailable())
    }

    async fn host_cameras(&self, _device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        Err(unavailable())
    }

    async fn list_applications(&self, _device_id: &str) -> TrailClientResult<ApplicationList> {
        Err(unavailable())
    }

    async fn application_context(&self, _device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        Err(unavailable())
    }

    async fn select_application(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn install_application(
        &self,
        _device_id: &str,
        _bundle: &Path,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn uninstall_application(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn launch_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _options: &ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn activate_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn terminate_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn reset_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn clear_application_data(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn application_details(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _include_data_size: bool,
    ) -> TrailClientResult<ApplicationDetails> {
        Err(unavailable())
    }

    async fn export_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _destination: &Path,
    ) -> TrailClientResult<ApplicationExport> {
        Err(unavailable())
    }

    async fn perform_notification(
        &self,
        _device_id: &str,
        _action: trail_client::NotificationAction,
    ) -> TrailClientResult<trail_client::NotificationReceipt> {
        Err(unavailable())
    }

    async fn open_url(&self, _device_id: &str, _url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        Err(unavailable())
    }

    async fn microphone_presets(&self, _application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unavailable())
    }

    async fn save_microphone_preset(
        &self,
        _preset: &MicrophonePreset,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unavailable())
    }

    async fn delete_microphone_preset(
        &self,
        _id: &str,
        _application_id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        Err(unavailable())
    }

    async fn saved_deep_links(&self, _application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        Err(unavailable())
    }

    async fn save_deep_link(
        &self,
        _application_id: &str,
        _name: &str,
        _url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        Err(unavailable())
    }

    async fn delete_saved_deep_link(
        &self,
        _application_id: &str,
        _link_id: &str,
    ) -> TrailClientResult<SavedDeepLinkDeletion> {
        Err(unavailable())
    }
}

#[async_trait]
impl TrailMcpClient for TrailClient {
    fn device_session_id(&self) -> Option<String> {
        Some(self.client_instance_id.clone())
    }

    fn take_daemon_notice(&self) -> Option<Notice> {
        TrailClient::take_daemon_notice(self)
    }

    async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        TrailClient::export_diagnostics(self, destination, note).await
    }

    async fn accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.read_accessibility_settings(device_id, mode).await
    }

    async fn perform_remote_access(
        &self,
        action: TrailRemoteAccessAction,
    ) -> TrailClientResult<TrailRemoteAccessStatus> {
        TrailClient::perform_remote_access(self, action).await
    }

    async fn marking_pending_requests_shown(&self, status: TrailRemoteAccessStatus) -> TrailRemoteAccessStatus {
        TrailClient::marking_pending_requests_shown(self, status).await
    }

    async fn application_icon_image(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationIconResult> {
        self.application_icon(device_id, application_id, None).await
    }

    fn command_link_report(&self) -> TrailClientResult<TrailCommandLinkReport> {
        Ok(TrailCommandLink::current().report(None))
    }

    fn change_command_link(&self, action: TrailCommandLinkAction) -> TrailClientResult<TrailCommandLinkReport> {
        TrailCommandLink::current()
            .perform(action)
            .map_err(|error| TrailClientError::new(TrailClientErrorCode::InvalidArgument, error.to_string()))
    }

    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        TrailClient::capture_agent_perception_snapshot(self, device_id, application_id, include).await
    }

    async fn perform_agent_input(
        &self,
        device_id: &str,
        action: &InputAction,
        options: InputOptions,
    ) -> TrailClientResult<ActionReceipt> {
        self.perform_input_action(device_id, action, InputOptions { agent_evidence: true, ..options }).await
    }

    async fn wait_for_agent_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: &InputCompletionPolicy,
        baseline: Option<&ObservationReference>,
        visual_baseline: Option<&VisualObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.wait_for_screen(device_id, application_id, policy, baseline, visual_baseline, true).await
    }

    async fn open_screen_stream_probe(&self, device_id: &str) -> TrailClientResult<Box<dyn ScreenStreamHandle>> {
        Ok(Box::new(self.open_screen_stream(device_id).await?))
    }

    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        self.start_network_traffic_relaunching(device_id, application_id, traffic_id, relaunch).await
    }

    async fn device_control(&self, device_id: &str) -> TrailClientResult<api::DeviceControlResponse> {
        TrailClient::device_control(self, device_id).await
    }

    async fn release_device_control(&self, device_id: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        TrailClient::release_device_control(self, device_id).await
    }

    async fn daemon_health(&self) -> TrailClientResult<Option<trail_api::HealthResponse>> {
        TrailClient::daemon_health(self).await
    }

    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        TrailClient::host_readiness(self).await
    }

    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        TrailClient::quit_settings(self).await
    }

    async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        TrailClient::change_quit_settings(self, keep_in_menu_bar, devices_on_quit).await
    }

    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        TrailClient::capture_settings(self).await
    }

    async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        TrailClient::change_capture_settings(self, records_device_sound, sound_reminder_suppressed).await
    }

    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        TrailClient::platform_setup(self).await
    }

    async fn start_platform_setup(&self, start: TrailPlatformSetupStart) -> TrailClientResult<TrailPlatformSetupJob> {
        TrailClient::start_platform_setup(self, start).await
    }

    async fn remove_platform_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        TrailClient::remove_platform_component(self, platform, component, confirm).await
    }

    async fn platform_setup_license(
        &self,
        platform: api::DevicePlatform,
        id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        TrailClient::platform_setup_license(self, platform, id).await
    }

    async fn cancel_platform_setup(
        &self,
        platform: api::DevicePlatform,
        component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        TrailClient::cancel_platform_setup(self, platform, component).await
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        TrailClient::detect_platform_setup(self).await
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        TrailClient::toolsets(self).await
    }

    async fn set_toolsets(&self, enabled: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        TrailClient::set_toolsets(self, enabled).await
    }

    async fn instances(&self) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        TrailClient::instances(self).await
    }

    async fn instance(&self, device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        TrailClient::instance(self, device_id).await
    }

    async fn open_instance(
        &self,
        build: &str,
        options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        TrailClient::open_instance(self, build, options).await
    }

    async fn discard_instance(&self, device_id: &str) -> TrailClientResult<trail_client_models::TrailInstanceList> {
        TrailClient::discard_instance(self, device_id).await
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        TrailClient::devices(self).await
    }

    async fn start_device(&self, device_id: &str, cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        TrailClient::start_device(self, device_id, cold_boot).await
    }

    async fn stop_device(&self, device_id: &str) -> TrailClientResult<DeviceStopReceipt> {
        TrailClient::stop_device(self, device_id).await
    }

    async fn restart_device(&self, device_id: &str) -> TrailClientResult<DeviceRestartReceipt> {
        TrailClient::restart_device(self, device_id).await
    }

    async fn resolve_device_model(&self, device_id: &str) -> TrailClientResult<DeviceModelDescriptor> {
        TrailClient::resolve_device_model(self, device_id).await
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        TrailClient::sessions(self).await
    }

    fn observe_devices(&self) -> Observations<api::DeviceListResponse> {
        self.observe(TrailObservationTopic::devices()).boxed()
    }

    fn observe_sessions(&self) -> Observations<api::ObserveSessionsValue> {
        self.observe(TrailObservationTopic::sessions()).boxed()
    }

    fn observe_toolsets(&self) -> Observations<api::ToolsetsResponse> {
        self.observe(TrailObservationTopic::toolsets()).boxed()
    }

    fn observe_application_context(&self, device_id: &str) -> Observations<api::ApplicationContextResponse> {
        self.observe(TrailObservationTopic::application_context(device_id)).boxed()
    }

    fn observe_app_permissions(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Observations<TrailObservedReading<api::AppPermissionsResponse>> {
        self.observe(TrailObservationTopic::permissions(device_id, application_id)).boxed()
    }

    fn observe_camera(&self, device_id: &str) -> Observations<TrailObservedReading<api::CameraRuntimeHealthResponse>> {
        self.observe(TrailObservationTopic::camera(device_id)).boxed()
    }

    fn observe_microphone(&self, device_id: &str) -> Observations<api::MicrophoneState> {
        self.observe(TrailObservationTopic::microphone(device_id)).boxed()
    }

    fn observe_sound_output(&self, device_id: &str) -> Observations<api::SoundOutputState> {
        self.observe(TrailObservationTopic::sound_output(device_id)).boxed()
    }

    fn observe_location_trip(&self, device_id: &str) -> Observations<api::LocationTripStatusResponse> {
        self.observe(TrailObservationTopic::location_trip(device_id)).boxed()
    }

    fn observe_location_trip_path(&self, device_id: &str) -> Observations<api::LocationTripPathResponse> {
        self.observe(TrailObservationTopic::location_trip_path(device_id)).boxed()
    }

    fn observe_device_drivers(&self, device_id: &str) -> Observations<api::DeviceDriversResponse> {
        self.observe(TrailObservationTopic::device_drivers(device_id)).boxed()
    }

    fn observe_screen_reader(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderStateResponse>> {
        self.observe(TrailObservationTopic::screen_reader(device_id)).boxed()
    }

    fn observe_screen_reader_cursor(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderReadResponse>> {
        self.observe(TrailObservationTopic::screen_reader_cursor(device_id)).boxed()
    }

    fn observe_network_condition(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkConditionStateResponse>> {
        self.observe(TrailObservationTopic::network_condition(device_id)).boxed()
    }

    fn observe_host_cameras(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::HostCameraCatalogResponse>> {
        self.observe(TrailObservationTopic::host_cameras(device_id)).boxed()
    }

    fn observe_screen_geometry(&self, device_id: &str) -> Observations<TrailObservedReading<api::ScreenInfoResponse>> {
        self.observe(TrailObservationTopic::screen_geometry(device_id)).boxed()
    }

    fn observe_location(&self, device_id: &str) -> Observations<TrailObservedReading<api::LocationReadbackResponse>> {
        self.observe(TrailObservationTopic::location(device_id)).boxed()
    }

    fn observe_location_places(&self) -> Observations<api::LocationPlacesResponse> {
        self.observe(TrailObservationTopic::location_places()).boxed()
    }

    fn observe_microphone_presets(&self, application_id: &str) -> Observations<api::MicrophonePresetCollection> {
        self.observe(TrailObservationTopic::microphone_presets(application_id)).boxed()
    }

    fn observe_deep_links(&self, application_id: &str) -> Observations<api::SavedDeepLinkCollectionResponse> {
        self.observe(TrailObservationTopic::deep_links(application_id)).boxed()
    }

    fn observe_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Observations<TrailObservedReading<api::AppDataSourcesResponse>> {
        self.observe(TrailObservationTopic::app_data_sources(device_id, application_id)).boxed()
    }

    fn observe_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> Observations<TrailObservedReading<api::AppDataContentResponse>> {
        self.observe(TrailObservationTopic::app_data_content(device_id, application_id, source_id)).boxed()
    }

    fn observe_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: u64,
        limit: Option<u64>,
        include_internal: bool,
    ) -> Observations<TrailObservedReading<api::AppDataTableResponse>> {
        self.observe(TrailObservationTopic::app_data_table(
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

    fn observe_perception(
        &self,
        device_id: &str,
        application_id: &str,
        interval_milliseconds: Option<u64>,
    ) -> Observations<TrailObservedReading<api::PerceptionSnapshotResponse>> {
        self.observe(TrailObservationTopic::perception(device_id, application_id, interval_milliseconds)).boxed()
    }

    fn observe_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
        interval_milliseconds: Option<u64>,
    ) -> Observations<TrailObservedReading<api::AccessibilityTreeResponse>> {
        self.observe(TrailObservationTopic::accessibility_tree(
            device_id,
            detail,
            application_id,
            include,
            interval_milliseconds,
        ))
        .boxed()
    }

    fn observe_screen_gate(&self, device_id: &str) -> Observations<ScreenGate> {
        self.observe(TrailObservationTopic::screen_gate(device_id)).boxed()
    }

    fn observe_fold(&self, device_id: &str) -> Observations<TrailObservedReading<api::DeviceFoldResponse>> {
        self.observe(TrailObservationTopic::device_fold(device_id)).boxed()
    }

    fn observe_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<u32>,
    ) -> Observations<TrailObservedReading<api::PerformanceSampleResponse>> {
        self.observe(TrailObservationTopic::performance(device_id, application_id, process_id)).boxed()
    }

    fn observe_simulator_services(
        &self,
        device_id: &str,
        bundle_id: Option<&str>,
    ) -> Observations<TrailObservedReading<api::SimulatorProfileResponse>> {
        self.observe(TrailObservationTopic::simulator_services(device_id, bundle_id)).boxed()
    }

    fn observe_accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> Observations<TrailObservedReading<api::AccessibilitySettingsResponse>> {
        self.observe(TrailObservationTopic::accessibility_settings(device_id, mode)).boxed()
    }

    fn observe_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Observations<TrailObservedReading<api::ReactNativeStatusResponse>> {
        self.observe(TrailObservationTopic::react_native(device_id, application_id)).boxed()
    }

    fn observe_network_traffic(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkTrafficStateResponse>> {
        self.observe(TrailObservationTopic::network_traffic(device_id)).boxed()
    }

    fn observe_biometric_enrollment(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::BiometricEnrollmentResponse>> {
        self.observe(TrailObservationTopic::biometric_enrollment(device_id)).boxed()
    }

    fn observe_applications(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ApplicationListResponse>> {
        self.observe(TrailObservationTopic::applications(device_id)).boxed()
    }

    fn observe_regional(&self, device_id: &str) -> Observations<TrailObservedReading<api::RegionalSettingsResponse>> {
        self.observe(TrailObservationTopic::regional(device_id)).boxed()
    }

    fn observe_rotation_lock(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::DeviceRotationLockResponse>> {
        self.observe(TrailObservationTopic::device_rotation_lock(device_id)).boxed()
    }

    fn observe_captures(&self) -> Observations<api::CaptureListResponse> {
        self.observe(TrailObservationTopic::captures()).boxed()
    }

    fn observe_command_link(&self) -> Observations<api::ObserveCommandLinkValue> {
        self.observe(TrailObservationTopic::command_link()).boxed()
    }

    async fn probe_session(&self, device_id: &str) -> TrailClientResult<SessionProbeResult> {
        TrailClient::probe_session(self, device_id).await
    }

    async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        TrailClient::screen_info(self, device_id).await
    }

    async fn full_page_screenshot(
        &self,
        device_id: &str,
        request: trail_client_models::ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        TrailClient::full_page_screenshot(self, device_id, request).await
    }

    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        TrailClient::capture_screen_image(self, device_id).await
    }

    async fn protected_screen_result(&self, device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        TrailClient::protected_screen_result(self, device_id).await
    }

    async fn prepare_device(&self, device_id: &str) -> TrailClientResult<DevicePrepareReceipt> {
        TrailClient::prepare_device(self, device_id, true).await
    }

    async fn forget_device(&self, device_id: &str) -> TrailClientResult<DeviceForgetReceipt> {
        TrailClient::forget_device(self, device_id).await
    }

    async fn delete_device(&self, device_id: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        TrailClient::delete_device(self, device_id).await
    }

    async fn use_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReceipt> {
        TrailClient::use_device(self, device_id).await
    }

    async fn release_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        TrailClient::release_device(self, device_id).await
    }

    async fn take_over_device(&self, device_id: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        TrailClient::take_over_device(self, device_id).await
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        TrailClient::physical_device_preferences(self).await
    }

    async fn set_physical_device_preferences(
        &self,
        preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        TrailClient::set_physical_device_preferences(self, preferences).await
    }

    async fn screen_reader_state(
        &self,
        device_id: &str,
        enabled: Option<bool>,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        TrailClient::screen_reader_state(self, device_id, enabled).await
    }

    async fn set_screen_reader_speech_rate(
        &self,
        device_id: &str,
        value: f64,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        TrailClient::set_screen_reader_speech_rate(self, device_id, value).await
    }

    async fn set_screen_reader_caption_panel(
        &self,
        device_id: &str,
        shown: bool,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        TrailClient::set_screen_reader_caption_panel(self, device_id, shown).await
    }

    async fn regional_settings(&self, device_id: &str) -> TrailClientResult<RegionalSettingsResult> {
        TrailClient::regional_settings(self, device_id).await
    }

    async fn apply_regional_changes(
        &self,
        device_id: &str,
        changes: &RegionalChanges,
        relaunch_arguments: &[String],
    ) -> TrailClientResult<RegionalChangeResult> {
        TrailClient::apply_regional_changes(self, device_id, changes, relaunch_arguments).await
    }

    async fn preview_regional_changes(
        &self,
        device_id: &str,
        changes: &RegionalChanges,
    ) -> TrailClientResult<RegionalChangeResult> {
        TrailClient::preview_regional_changes(self, device_id, changes).await
    }

    async fn perform_screen_reader_command(
        &self,
        device_id: &str,
        command: api::ScreenReaderCommand,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        TrailClient::perform_screen_reader_command(self, device_id, command).await
    }

    async fn move_screen_reader_cursor(
        &self,
        device_id: &str,
        target: &ScreenReaderCursorTarget,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        TrailClient::move_screen_reader_cursor(self, device_id, target).await
    }

    async fn read_screen_reader(
        &self,
        device_id: &str,
        read: api::ScreenReaderReadKind,
        since: Option<u64>,
    ) -> TrailClientResult<ScreenReaderReadResult> {
        TrailClient::read_screen_reader(self, device_id, read, since).await
    }

    async fn scroll_agent(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        TrailClient::scroll_agent(self, device_id, request).await
    }

    async fn wait_for_agent_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        TrailClient::wait_for_agent_element(
            self,
            device_id,
            application_id,
            condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
        )
        .await
    }

    async fn run_action_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
        agent_evidence: bool,
    ) -> TrailClientResult<TrailActionBatchResult> {
        TrailClient::run_action_batch(self, device_id, steps, secrets, batch_id, agent_evidence).await
    }

    async fn read_action_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        TrailClient::read_action_batch(self, batch_id).await
    }

    async fn assert_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: &ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: Option<u64>,
        agent_evidence: bool,
    ) -> TrailClientResult<TrailElementAssertion> {
        TrailClient::assert_element(
            self,
            device_id,
            application_id,
            condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
            agent_evidence,
        )
        .await
    }

    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        TrailClient::tool_capabilities(self, device_id).await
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
        TrailClient::read_log_backfill(self, device_id, scope, application_id, limit, lookback_seconds, source).await
    }

    async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        TrailClient::export_log_archive(self, device_id, lookback_seconds, destination_directory).await
    }

    async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        TrailClient::sample_performance(self, device_id, application_id, process_id).await
    }

    async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        TrailClient::list_app_data_sources(self, device_id, application_id).await
    }

    async fn read_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        TrailClient::read_app_data_content(self, device_id, application_id, source_id).await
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
        TrailClient::read_app_data_table(
            self,
            device_id,
            application_id,
            source_id,
            table,
            offset,
            limit,
            include_internal,
        )
        .await
    }

    async fn capture_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        TrailClient::capture_accessibility_tree(self, device_id, detail, application_id, include).await
    }

    async fn accessibility_hit_test(
        &self,
        device_id: &str,
        point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        TrailClient::accessibility_hit_test(self, device_id, point).await
    }

    async fn apply_accessibility_setting(
        &self,
        device_id: &str,
        key: api::AccessibilitySettingKey,
        value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        TrailClient::apply_accessibility_setting(self, device_id, key, value).await
    }

    async fn restore_accessibility_settings(
        &self,
        device_id: &str,
        settings: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        TrailClient::restore_accessibility_settings(self, device_id, settings).await
    }

    async fn restart_accessibility_service(
        &self,
        device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        TrailClient::restart_accessibility_service(self, device_id).await
    }

    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        place: Option<&LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        TrailClient::set_location(self, device_id, latitude, longitude, place).await
    }

    async fn clear_location(&self, device_id: &str) -> TrailClientResult<LocationMutationResult> {
        TrailClient::clear_location(self, device_id).await
    }

    async fn current_location(&self, device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        TrailClient::current_location(self, device_id).await
    }

    async fn location_places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        TrailClient::location_places(self).await
    }

    async fn save_location_place(
        &self,
        id: Option<Uuid>,
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
        pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        TrailClient::save_location_place(self, id, name, detail, coordinates, place_id, pinned).await
    }

    async fn set_location_place_pinned(&self, id: Uuid, pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        TrailClient::set_location_place_pinned(self, id, pinned).await
    }

    async fn search_location_places(
        &self,
        query: &str,
        device_id: Option<&str>,
        limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        TrailClient::search_location_places(self, query, device_id, limit).await
    }

    async fn delete_location_place(&self, id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        TrailClient::delete_location_place(self, id).await
    }

    async fn start_location_trip(
        &self,
        device_id: &str,
        destination: &LocationTripDestination,
        mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        TrailClient::start_location_trip(self, device_id, destination, mode).await
    }

    async fn location_trip(&self, device_id: &str) -> TrailClientResult<LocationTripStatus> {
        TrailClient::location_trip(self, device_id).await
    }

    async fn control_location_trip(
        &self,
        device_id: &str,
        action: api::LocationTripControlAction,
        mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        TrailClient::control_location_trip(self, device_id, action, mode).await
    }

    async fn device_fold(&self, device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        TrailClient::device_fold(self, device_id).await
    }

    async fn change_device_fold(
        &self,
        device_id: &str,
        target: DeviceFoldTarget,
        orientation: Option<api::DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        TrailClient::change_device_fold(self, device_id, target, orientation, sweep_milliseconds).await
    }

    async fn change_device_orientation(
        &self,
        device_id: &str,
        orientation: api::DevicePhysicalOrientation,
    ) -> TrailClientResult<DeviceOrientationChangeResult> {
        TrailClient::change_device_orientation(self, device_id, orientation).await
    }

    async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        TrailClient::device_rotation_lock(self, device_id).await
    }

    async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        TrailClient::set_device_rotation_lock(self, device_id, automatic).await
    }

    async fn start_physical_device_pairing(
        &self,
        platform: api::DevicePlatform,
        method: api::PhysicalDevicePairingMethod,
        code: Option<&str>,
        address: Option<&str>,
    ) -> TrailClientResult<PhysicalDevicePairingTicket> {
        TrailClient::start_physical_device_pairing(self, platform, method, code, address).await
    }

    async fn physical_device_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairingTicket> {
        TrailClient::physical_device_pairing(self, id).await
    }

    async fn cancel_physical_device_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairing> {
        TrailClient::cancel_physical_device_pairing(self, id).await
    }

    async fn connect_physical_device(
        &self,
        platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        TrailClient::connect_physical_device(self, platform, address).await
    }

    async fn disconnect_physical_device(
        &self,
        platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        TrailClient::disconnect_physical_device(self, platform, address).await
    }

    async fn disconnect_device_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        TrailClient::disconnect_device_wifi(self, device_id).await
    }

    async fn use_device_over_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        TrailClient::use_device_over_wifi(self, device_id).await
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        TrailClient::restart_adb_server(self).await
    }

    fn observe_device_pairings(&self) -> Observations<api::PhysicalDevicePairingsResponse> {
        self.observe(TrailObservationTopic::device_pairings()).boxed()
    }

    async fn present_device(&self, device_id: &str) -> TrailClientResult<DevicePresentationResult> {
        TrailClient::present_device(self, device_id).await
    }

    async fn diagnose_device_frame(&self, device_id: &str) -> TrailClientResult<DeviceShellFrameDiagnosisReport> {
        TrailClient::diagnose_device_frame(self, device_id).await
    }

    async fn repair_device_frame(
        &self,
        device_id: &str,
        confirm: bool,
    ) -> TrailClientResult<DeviceShellFrameRepairReport> {
        TrailClient::repair_device_frame(self, device_id, confirm).await
    }

    async fn start_capture(
        &self,
        device_id: &str,
        kind: api::CaptureKind,
        application_id: Option<&str>,
        device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        TrailClient::start_capture(self, device_id, kind, application_id, device_sound).await
    }

    async fn stop_capture(&self, capture_id: &str) -> TrailClientResult<CaptureResult> {
        TrailClient::stop_capture(self, capture_id).await
    }

    async fn list_captures(
        &self,
        device_id: Option<&str>,
        kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        TrailClient::list_captures(self, device_id, kind).await
    }

    async fn export_capture(
        &self,
        reference: &CaptureReference,
        options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        TrailClient::export_capture(self, reference, options).await
    }

    async fn read_capture(&self, reference: &CaptureReference) -> TrailClientResult<CaptureResult> {
        TrailClient::read_capture(self, reference).await
    }

    async fn import_capture(&self, path: &str) -> TrailClientResult<CaptureImportResult> {
        TrailClient::import_capture(self, path).await
    }

    async fn delete_captures(&self, capture_ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        TrailClient::delete_captures(self, capture_ids).await
    }

    async fn list_crashes(&self, query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        TrailClient::list_crashes(self, query).await
    }

    async fn read_crash(
        &self,
        reference: &str,
        detail: api::CrashDetail,
        wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        TrailClient::read_crash(self, reference, detail, wait).await
    }

    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        TrailClient::simulator_profile_catalog(self).await
    }

    async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        TrailClient::network_sharing(self).await
    }

    async fn change_network_sharing(
        &self,
        change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        TrailClient::change_network_sharing(self, change).await
    }

    async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        TrailClient::start_network_sharing_invitation(self).await
    }

    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        TrailClient::web_mirror(self).await
    }

    async fn change_web_mirror(&self, enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        TrailClient::change_web_mirror(self, enabled).await
    }

    async fn simulator_profile(
        &self,
        device_id: Option<&str>,
        bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        TrailClient::simulator_profile(self, device_id, bundle_id).await
    }

    async fn change_simulator_profile(
        &self,
        change: TrailSimulatorProfileChange,
        device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        TrailClient::change_simulator_profile(self, change, device_id).await
    }

    async fn measure_simulator_profile(
        &self,
        device_id: &str,
        top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        TrailClient::measure_simulator_profile(self, device_id, top_count).await
    }

    async fn list_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        TrailClient::list_app_permissions(self, device_id, bundle_id).await
    }

    async fn set_app_permission(
        &self,
        device_id: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        TrailClient::set_app_permission(self, device_id, bundle_id, kind, status).await
    }

    async fn reset_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        TrailClient::reset_app_permissions(self, device_id, bundle_id).await
    }

    async fn detect_biometric_prompt(&self, device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        TrailClient::detect_biometric_prompt(self, device_id).await
    }

    async fn biometric_enrollment(&self, device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        TrailClient::biometric_enrollment(self, device_id).await
    }

    async fn set_biometric_enrollment(
        &self,
        device_id: &str,
        enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        TrailClient::set_biometric_enrollment(self, device_id, enrolled).await
    }

    async fn respond_to_biometric_prompt(
        &self,
        device_id: &str,
        outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        TrailClient::respond_to_biometric_prompt(self, device_id, outcome).await
    }

    async fn read_clipboard(&self, device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        TrailClient::read_clipboard(self, device_id).await
    }

    async fn validate_scenario(&self, source: &str, file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        TrailClient::validate_scenario(self, source, file_name).await
    }

    async fn start_scenario_run(
        &self,
        device_id: &str,
        source: &str,
        file_name: &str,
        environment: &BTreeMap<String, String>,
        evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        TrailClient::start_scenario_run(self, device_id, source, file_name, environment, evidence).await
    }

    async fn read_scenario_run(
        &self,
        selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        TrailClient::read_scenario_run(self, selector).await
    }

    async fn cancel_scenario_run(
        &self,
        selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        TrailClient::cancel_scenario_run(self, selector).await
    }

    async fn scenario_schema(&self) -> TrailClientResult<Vec<u8>> {
        TrailClient::scenario_schema(self).await
    }

    async fn follow_scenario_run(
        &self,
        device_id: &str,
        run_id: &str,
        deadline: Option<Instant>,
        progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        TrailClient::follow_scenario_run(self, device_id, run_id, deadline, progress).await
    }

    async fn write_clipboard(&self, device_id: &str, text: &str) -> TrailClientResult<ClipboardWriteResult> {
        TrailClient::write_clipboard(self, device_id, text).await
    }

    async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: &NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        TrailClient::configure_network_proxy(self, device_id, configuration).await
    }

    async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        TrailClient::clear_network_proxy(self, device_id).await
    }

    async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        TrailClient::probe_network_proxy(self, device_id, traffic_id, application_id).await
    }

    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        TrailClient::network_traffic_state(self, device_id).await
    }

    async fn react_native_status(&self, device_id: &str, application_id: &str) -> TrailClientResult<ReactNativeStatus> {
        TrailClient::react_native_status(self, device_id, application_id).await
    }

    async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        TrailClient::reconnect_react_native(self, device_id, application_id).await
    }

    async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        TrailClient::stop_network_traffic(self, device_id).await
    }

    async fn read_network_flow_body(
        &self,
        traffic_id: &str,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        TrailClient::read_network_flow_body(self, traffic_id, flow_id, direction).await
    }

    async fn export_network_har(&self, traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        TrailClient::export_network_har(self, traffic_id).await
    }

    async fn network_condition_state(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        TrailClient::network_condition_state(self, traffic_id).await
    }

    async fn apply_network_condition(
        &self,
        traffic_id: &str,
        condition: &NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        TrailClient::apply_network_condition(self, traffic_id, condition).await
    }

    async fn clear_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        TrailClient::clear_network_condition(self, traffic_id).await
    }

    async fn reconcile_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        TrailClient::reconcile_network_condition(self, traffic_id).await
    }

    async fn query_network_flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: api::NetworkFlowQueryOperation,
        flow_id: Option<&str>,
        limit: i64,
        filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        TrailClient::query_network_flows(self, device_id, traffic_id, operation, flow_id, limit, filter).await
    }

    async fn microphone(&self, device_id: &str) -> TrailClientResult<MicrophoneState> {
        TrailClient::microphone(self, device_id).await
    }

    async fn set_microphone(
        &self,
        selection: &MicrophoneSelection,
        device_id: &str,
    ) -> TrailClientResult<MicrophoneState> {
        TrailClient::set_microphone(self, selection, device_id).await
    }

    async fn sound_output(&self, device_id: &str) -> TrailClientResult<SoundOutputState> {
        TrailClient::sound_output(self, device_id).await
    }

    async fn change_sound_output(
        &self,
        change: &SoundOutputChange,
        device_id: &str,
    ) -> TrailClientResult<SoundOutputState> {
        TrailClient::change_sound_output(self, change, device_id).await
    }

    async fn describe_camera(&self, device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        TrailClient::describe_camera(self, device_id).await
    }

    async fn set_camera_source(
        &self,
        device_id: &str,
        selection: &CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        TrailClient::set_camera_source(self, device_id, selection).await
    }

    async fn clear_camera(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        TrailClient::clear_camera(self, device_id).await
    }

    async fn camera_runtime_health(&self, device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        TrailClient::camera_runtime_health(self, device_id).await
    }

    async fn restart_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        TrailClient::restart_camera_runtime(self, device_id).await
    }

    async fn release_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        TrailClient::release_camera_runtime(self, device_id).await
    }

    async fn confirm_camera_active(&self, device_id: &str) -> TrailClientResult<CameraActivationConfirmationResult> {
        TrailClient::confirm_camera_active(self, device_id).await
    }

    async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        TrailClient::capture_camera_preview(self, device_id, max_width, format).await
    }

    async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<CameraCodesResult> {
        TrailClient::read_camera_codes(self, device_id).await
    }

    async fn host_cameras(&self, device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        TrailClient::host_cameras(self, device_id).await
    }

    async fn list_applications(&self, device_id: &str) -> TrailClientResult<ApplicationList> {
        TrailClient::list_applications(self, device_id).await
    }

    async fn application_context(&self, device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        TrailClient::application_context(self, device_id).await
    }

    async fn select_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::select_application(self, device_id, application_id).await
    }

    async fn install_application(
        &self,
        device_id: &str,
        bundle: &Path,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::install_application(self, device_id, bundle).await
    }

    async fn uninstall_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::uninstall_application(self, device_id, application_id).await
    }

    async fn launch_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: &ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::launch_application(self, device_id, application_id, options).await
    }

    async fn activate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::activate_application(self, device_id, application_id).await
    }

    async fn terminate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::terminate_application(self, device_id, application_id).await
    }

    async fn reset_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::reset_application(self, device_id, application_id).await
    }

    async fn clear_application_data(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::clear_application_data(self, device_id, application_id).await
    }

    async fn application_details(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailClientResult<ApplicationDetails> {
        TrailClient::application_details(self, device_id, application_id, include_data_size).await
    }

    async fn export_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        destination: &Path,
    ) -> TrailClientResult<ApplicationExport> {
        TrailClient::export_application(self, device_id, application_id, destination).await
    }

    async fn perform_notification(
        &self,
        device_id: &str,
        action: trail_client::NotificationAction,
    ) -> TrailClientResult<trail_client::NotificationReceipt> {
        TrailClient::perform_notification(self, device_id, action).await
    }

    async fn open_url(&self, device_id: &str, url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        TrailClient::open_url(self, device_id, url).await
    }

    async fn microphone_presets(&self, application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        TrailClient::microphone_presets(self, application_id).await
    }

    async fn save_microphone_preset(&self, preset: &MicrophonePreset) -> TrailClientResult<MicrophonePresetCollection> {
        TrailClient::save_microphone_preset(self, preset).await
    }

    async fn delete_microphone_preset(
        &self,
        id: &str,
        application_id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        TrailClient::delete_microphone_preset(self, id, application_id).await
    }

    async fn saved_deep_links(&self, application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        TrailClient::saved_deep_links(self, application_id).await
    }

    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        TrailClient::save_deep_link(self, application_id, name, url).await
    }

    async fn delete_saved_deep_link(
        &self,
        application_id: &str,
        link_id: &str,
    ) -> TrailClientResult<SavedDeepLinkDeletion> {
        TrailClient::delete_saved_deep_link(self, application_id, link_id).await
    }
}
