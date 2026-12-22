//! What the tools ask of Trail. Each method is one operation of the daemon client; a result is the
//! JSON document of the client's model.

use std::collections::BTreeMap;
use std::path::Path;

use async_trait::async_trait;
use serde_json::Value;
use trail_base::{DevicePlatform, EventStream};
use trail_client::TrailClientResult;
use trail_client::installation::Notice;

use crate::toolsets::Toolsets;
use crate::values::*;

/// One reading of an observation topic.
#[derive(Debug, Clone, PartialEq)]
pub struct Observed {
    pub value: Value,
    /// The topic is reconnecting: the value is the last one read.
    pub stale: bool,
}

pub type ObservedStream = EventStream<TrailClientResult<Observed>>;

/// A screen stream opened for a probe.
#[async_trait]
pub trait ScreenStreamHandle: Send + Sync {
    fn opened(&self) -> Value;
    async fn close(&self) -> TrailClientResult<()>;
}

/// Which Capture: one in the gallery by id, or a `.trailcapture` package anywhere on the daemon's
/// host by absolute path.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CaptureReference {
    Id(String),
    Path(String),
}

// One method per daemon operation; some operations take more inputs than clippy likes.
#[allow(clippy::too_many_arguments)]
#[async_trait]
pub trait TrailMcpClient: Send + Sync {
    fn device_session_id(&self) -> Option<String>;

    fn take_daemon_notice(&self) -> Option<Notice> {
        None
    }

    async fn daemon_health(&self) -> TrailClientResult<Value>;
    async fn host_readiness(&self) -> TrailClientResult<Value>;
    async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn quit_settings(&self) -> TrailClientResult<Value>;
    async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<TrailQuitDevicesPolicy>,
    ) -> TrailClientResult<Value>;
    async fn capture_settings(&self) -> TrailClientResult<Value>;
    async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<Value>;
    async fn platform_setup(&self) -> TrailClientResult<Value>;
    async fn start_platform_setup(
        &self,
        platform: DevicePlatform,
        confirm: bool,
        build: Option<&str>,
        model: Option<&str>,
        accepted_licenses: &[String],
        system_version: Option<&str>,
        device_name: Option<&str>,
        components: &[String],
    ) -> TrailClientResult<Value>;
    async fn platform_setup_license(
        &self,
        platform: DevicePlatform,
        id: &str,
    ) -> TrailClientResult<Value>;
    async fn cancel_platform_setup(&self, platform: DevicePlatform) -> TrailClientResult<Value>;
    async fn detect_platform_setup(&self) -> TrailClientResult<Value>;
    async fn toolsets(&self) -> TrailClientResult<Value>;
    async fn set_toolsets(&self, enabled: &Toolsets) -> TrailClientResult<Value>;
    async fn devices(&self) -> TrailClientResult<Value>;
    async fn start_device(&self, device_id: &str, cold_boot: bool) -> TrailClientResult<Value>;
    async fn stop_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn restart_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn resolve_device_model(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn sessions(&self) -> TrailClientResult<Value>;
    fn observe_devices(&self) -> ObservedStream;
    fn observe_sessions(&self) -> ObservedStream;
    fn observe_toolsets(&self) -> ObservedStream;
    fn observe_application_context(&self, device_id: &str) -> ObservedStream;
    fn observe_app_permissions(&self, device_id: &str, application_id: &str) -> ObservedStream;
    fn observe_camera(&self, device_id: &str) -> ObservedStream;
    fn observe_microphone(&self, device_id: &str) -> ObservedStream;
    fn observe_location_trip(&self, device_id: &str) -> ObservedStream;
    fn observe_location_trip_path(&self, device_id: &str) -> ObservedStream;
    fn observe_device_drivers(&self, device_id: &str) -> ObservedStream;
    fn observe_screen_reader(&self, device_id: &str) -> ObservedStream;
    fn observe_screen_reader_cursor(&self, device_id: &str) -> ObservedStream;
    fn observe_network_condition(&self, device_id: &str) -> ObservedStream;
    fn observe_host_cameras(&self, device_id: &str) -> ObservedStream;
    fn observe_screen_geometry(&self, device_id: &str) -> ObservedStream;
    fn observe_location(&self, device_id: &str) -> ObservedStream;
    fn observe_location_places(&self) -> ObservedStream;
    fn observe_microphone_presets(&self, application_id: &str) -> ObservedStream;
    fn observe_deep_links(&self, application_id: &str) -> ObservedStream;
    fn observe_app_data_sources(&self, device_id: &str, application_id: &str) -> ObservedStream;
    fn observe_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> ObservedStream;
    fn observe_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
    ) -> ObservedStream;
    fn observe_perception(
        &self,
        device_id: &str,
        application_id: &str,
        interval_milliseconds: Option<i64>,
    ) -> ObservedStream;
    fn observe_accessibility_tree(
        &self,
        device_id: &str,
        detail: AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[AccessibilityTreeLayer],
        interval_milliseconds: Option<i64>,
    ) -> ObservedStream;
    fn observe_screen_gate(&self, device_id: &str) -> ObservedStream;
    fn observe_fold(&self, device_id: &str) -> ObservedStream;
    fn observe_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> ObservedStream;
    fn observe_simulator_services(
        &self,
        device_id: &str,
        bundle_id: Option<&str>,
    ) -> ObservedStream;
    fn observe_accessibility_settings(
        &self,
        device_id: &str,
        mode: AccessibilitySettingsReadMode,
    ) -> ObservedStream;
    fn observe_react_native(&self, device_id: &str, application_id: &str) -> ObservedStream;
    fn observe_network_traffic(&self, device_id: &str) -> ObservedStream;
    fn observe_biometric_enrollment(&self, device_id: &str) -> ObservedStream;
    fn observe_applications(&self, device_id: &str) -> ObservedStream;
    fn observe_regional(&self, device_id: &str) -> ObservedStream;
    fn observe_rotation_lock(&self, device_id: &str) -> ObservedStream;
    fn observe_captures(&self) -> ObservedStream;
    fn observe_command_link(&self) -> ObservedStream;
    fn command_link_report(&self) -> TrailClientResult<Value>;
    fn change_command_link(&self, action: TrailCommandLinkAction) -> TrailClientResult<Value>;
    async fn probe_session(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn screen_info(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn protected_screen_result(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn forget_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn delete_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn use_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn release_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn take_over_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn device_control(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn release_device_control(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn physical_device_preferences(&self) -> TrailClientResult<Value>;
    async fn set_physical_device_preferences(&self, preferences: Value)
    -> TrailClientResult<Value>;
    async fn capture_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn capture_agent_perception_snapshot_including(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include: &[PerceptionLayer],
    ) -> TrailClientResult<Value>;
    async fn perform_input(
        &self,
        device_id: &str,
        action: Value,
        action_id: Option<&str>,
        completion: Value,
        scroll_into_view: bool,
        expect_screen_reader: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn perform_agent_input(
        &self,
        device_id: &str,
        action: Value,
        action_id: Option<&str>,
        completion: Value,
        scroll_into_view: bool,
        expect_screen_reader: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn screen_reader_state(
        &self,
        device_id: &str,
        enabled: Option<bool>,
    ) -> TrailClientResult<Value>;
    async fn set_screen_reader_speech_rate(
        &self,
        device_id: &str,
        value: f64,
    ) -> TrailClientResult<Value>;
    async fn set_screen_reader_caption_panel(
        &self,
        device_id: &str,
        shown: bool,
    ) -> TrailClientResult<Value>;
    async fn regional_settings(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn apply_regional_changes(
        &self,
        device_id: &str,
        changes: Value,
        relaunch_arguments: &[String],
    ) -> TrailClientResult<Value>;
    async fn preview_regional_changes(
        &self,
        device_id: &str,
        changes: Value,
    ) -> TrailClientResult<Value>;
    async fn perform_screen_reader_command(
        &self,
        device_id: &str,
        command: ScreenReaderCommand,
    ) -> TrailClientResult<Value>;
    async fn move_screen_reader_cursor(
        &self,
        device_id: &str,
        target: Value,
    ) -> TrailClientResult<Value>;
    async fn read_screen_reader(
        &self,
        device_id: &str,
        read: ScreenReaderReadKind,
        since: Option<u64>,
    ) -> TrailClientResult<Value>;
    async fn scroll_agent(&self, device_id: &str, request: Value) -> TrailClientResult<Value>;
    async fn wait_for_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: Value,
        baseline: Option<Value>,
        visual_baseline: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn wait_for_agent_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: Value,
        baseline: Option<Value>,
        visual_baseline: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn wait_for_agent_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: Value,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<Value>;
    async fn open_screen_stream_probe(
        &self,
        device_id: &str,
    ) -> TrailClientResult<Box<dyn ScreenStreamHandle>>;
    async fn run_action_batch(
        &self,
        device_id: &str,
        steps: &[Value],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
        agent_evidence: bool,
    ) -> TrailClientResult<Value>;
    async fn read_action_batch(&self, batch_id: &str) -> TrailClientResult<Value>;
    async fn assert_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: Value,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: Option<u64>,
        agent_evidence: bool,
    ) -> TrailClientResult<Value>;
    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn read_log_backfill(
        &self,
        device_id: &str,
        scope: LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
        source: Option<LogSource>,
    ) -> TrailClientResult<Value>;
    async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<Value>;
    async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<Value>;
    async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn read_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> TrailClientResult<Value>;
    async fn read_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailClientResult<Value>;
    async fn capture_accessibility_tree(
        &self,
        device_id: &str,
        detail: AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[AccessibilityTreeLayer],
    ) -> TrailClientResult<Value>;
    async fn accessibility_hit_test(
        &self,
        device_id: &str,
        point: Value,
    ) -> TrailClientResult<Value>;
    async fn accessibility_settings(
        &self,
        device_id: &str,
        mode: AccessibilitySettingsReadMode,
    ) -> TrailClientResult<Value>;
    async fn apply_accessibility_setting(
        &self,
        device_id: &str,
        key: Value,
        value: &str,
    ) -> TrailClientResult<Value>;
    async fn restore_accessibility_settings(
        &self,
        device_id: &str,
        settings: &[Value],
    ) -> TrailClientResult<Value>;
    async fn restart_accessibility_service(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        place: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn clear_location(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn current_location(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn location_places(&self) -> TrailClientResult<Value>;
    async fn save_location_place(
        &self,
        id: Option<&str>,
        name: &str,
        detail: Option<&str>,
        coordinates: Value,
        place_id: Option<&str>,
        pinned: Option<bool>,
    ) -> TrailClientResult<Value>;
    async fn set_location_place_pinned(&self, id: &str, pinned: bool) -> TrailClientResult<Value>;
    async fn search_location_places(
        &self,
        query: &str,
        device_id: Option<&str>,
        limit: Option<i64>,
    ) -> TrailClientResult<Value>;
    async fn delete_location_place(&self, id: &str) -> TrailClientResult<Value>;
    async fn start_location_trip(
        &self,
        device_id: &str,
        destination: Value,
        mode: LocationTravelMode,
    ) -> TrailClientResult<Value>;
    async fn location_trip(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn control_location_trip(
        &self,
        device_id: &str,
        action: Value,
        mode: Option<LocationTravelMode>,
    ) -> TrailClientResult<Value>;
    async fn device_fold(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn change_device_fold(
        &self,
        device_id: &str,
        target: Value,
        orientation: Option<DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<Value>;
    async fn change_device_orientation(
        &self,
        device_id: &str,
        orientation: DevicePhysicalOrientation,
    ) -> TrailClientResult<Value>;
    async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<Value>;
    async fn start_physical_device_pairing(
        &self,
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        code: Option<&str>,
        address: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn physical_device_pairing(&self, id: &str) -> TrailClientResult<Value>;
    async fn cancel_physical_device_pairing(&self, id: &str) -> TrailClientResult<Value>;
    async fn connect_physical_device(
        &self,
        platform: DevicePlatform,
        address: &str,
    ) -> TrailClientResult<Value>;
    async fn disconnect_physical_device(
        &self,
        platform: DevicePlatform,
        address: &str,
    ) -> TrailClientResult<Value>;
    async fn disconnect_device_wifi(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn use_device_over_wifi(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn restart_adb_server(&self) -> TrailClientResult<()>;
    fn observe_device_pairings(&self) -> ObservedStream;
    async fn present_device(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn diagnose_device_frame(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn repair_device_frame(&self, device_id: &str, confirm: bool)
    -> TrailClientResult<Value>;
    async fn start_capture(
        &self,
        device_id: &str,
        kind: Value,
        application_id: Option<&str>,
        device_sound: Option<bool>,
    ) -> TrailClientResult<Value>;
    async fn stop_capture(&self, capture_id: &str) -> TrailClientResult<Value>;
    async fn list_captures(
        &self,
        device_id: Option<&str>,
        kind: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn export_capture(
        &self,
        reference: &CaptureReference,
        options: Value,
    ) -> TrailClientResult<Value>;
    async fn read_capture(&self, reference: &CaptureReference) -> TrailClientResult<Value>;
    async fn import_capture(&self, path: &str) -> TrailClientResult<Value>;
    async fn delete_captures(&self, capture_ids: &[String]) -> TrailClientResult<Value>;
    async fn list_crashes(&self, query: Value) -> TrailClientResult<Value>;
    async fn read_crash(
        &self,
        reference: &str,
        detail: Value,
        wait: Option<Value>,
    ) -> TrailClientResult<Value>;
    async fn simulator_profile_catalog(&self) -> TrailClientResult<Value>;
    async fn perform_remote_access(&self, action: Value) -> TrailClientResult<Value>;
    async fn network_sharing(&self) -> TrailClientResult<Value>;
    async fn change_network_sharing(&self, change: Value) -> TrailClientResult<Value>;
    async fn simulator_profile(
        &self,
        device_id: Option<&str>,
        bundle_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn change_simulator_profile(
        &self,
        change: Value,
        device_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn measure_simulator_profile(
        &self,
        device_id: &str,
        top_count: i64,
    ) -> TrailClientResult<Value>;
    async fn list_app_permissions(
        &self,
        device_id: &str,
        bundle_id: &str,
    ) -> TrailClientResult<Value>;
    async fn set_app_permission(
        &self,
        device_id: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
    ) -> TrailClientResult<Value>;
    async fn reset_app_permissions(
        &self,
        device_id: &str,
        bundle_id: &str,
    ) -> TrailClientResult<Value>;
    async fn detect_biometric_prompt(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn biometric_enrollment(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn set_biometric_enrollment(
        &self,
        device_id: &str,
        enrolled: bool,
    ) -> TrailClientResult<Value>;
    async fn respond_to_biometric_prompt(
        &self,
        device_id: &str,
        outcome: Value,
    ) -> TrailClientResult<Value>;
    async fn read_clipboard(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn validate_scenario(&self, source: &str, file_name: &str) -> TrailClientResult<Value>;
    async fn start_scenario_run(
        &self,
        device_id: &str,
        source: &str,
        file_name: &str,
        environment: &BTreeMap<String, String>,
    ) -> TrailClientResult<Value>;
    async fn read_scenario_run(&self, selector: Value) -> TrailClientResult<Value>;
    async fn cancel_scenario_run(&self, selector: Value) -> TrailClientResult<Value>;
    async fn scenario_schema(&self) -> TrailClientResult<Value>;
    async fn follow_scenario_run(
        &self,
        device_id: &str,
        run_id: &str,
        deadline: Option<Value>,
        progress: Value,
    ) -> TrailClientResult<Value>;
    async fn write_clipboard(&self, device_id: &str, text: &str) -> TrailClientResult<Value>;
    async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: Value,
    ) -> TrailClientResult<Value>;
    async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<Value>;
    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn react_native_status(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn read_network_flow_body(
        &self,
        traffic_id: &str,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> TrailClientResult<Value>;
    async fn export_network_har(&self, traffic_id: &str) -> TrailClientResult<Value>;
    async fn network_condition_state(&self, traffic_id: &str) -> TrailClientResult<Value>;
    async fn apply_network_condition(
        &self,
        traffic_id: &str,
        condition: Value,
    ) -> TrailClientResult<Value>;
    async fn clear_network_condition(&self, traffic_id: &str) -> TrailClientResult<Value>;
    async fn reconcile_network_condition(&self, traffic_id: &str) -> TrailClientResult<Value>;
    async fn query_network_flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: NetworkFlowQueryOperation,
        flow_id: Option<&str>,
        limit: i64,
        filter: Value,
    ) -> TrailClientResult<Value>;
    async fn microphone(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn set_microphone(&self, selection: Value, device_id: &str) -> TrailClientResult<Value>;
    async fn describe_camera(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn set_camera_source(
        &self,
        device_id: &str,
        selection: Value,
    ) -> TrailClientResult<Value>;
    async fn clear_camera(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn camera_runtime_health(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn restart_camera_runtime(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn release_camera_runtime(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn confirm_camera_active(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: CameraPreviewFormat,
    ) -> TrailClientResult<Value>;
    async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn host_cameras(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn list_applications(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn application_context(&self, device_id: &str) -> TrailClientResult<Value>;
    async fn select_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn install_application(
        &self,
        device_id: &str,
        bundle_url: &Path,
    ) -> TrailClientResult<Value>;
    async fn uninstall_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn launch_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: Value,
    ) -> TrailClientResult<Value>;
    async fn activate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn terminate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn reset_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn clear_application_data(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<Value>;
    async fn application_details(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailClientResult<Value>;
    async fn export_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        destination: &Path,
    ) -> TrailClientResult<Value>;
    async fn open_url(&self, device_id: &str, url: &Path) -> TrailClientResult<Value>;
    async fn application_icon_image(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn microphone_presets(&self, application_id: &str) -> TrailClientResult<Value>;
    async fn save_microphone_preset(&self, preset: Value) -> TrailClientResult<Value>;
    async fn delete_microphone_preset(
        &self,
        id: &str,
        application_id: &str,
    ) -> TrailClientResult<Value>;
    async fn saved_deep_links(&self, application_id: &str) -> TrailClientResult<Value>;
    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &Path,
    ) -> TrailClientResult<Value>;
    async fn delete_saved_deep_link(
        &self,
        application_id: &str,
        link_id: &str,
    ) -> TrailClientResult<Value>;
}
