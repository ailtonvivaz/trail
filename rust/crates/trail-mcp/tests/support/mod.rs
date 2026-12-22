//! A client with no daemon behind it: only what the server itself reads answers.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_base::{Buffering, DevicePlatform, event_stream};
use trail_client::installation::Notice;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_mcp::client::{CaptureReference, ObservedStream, ScreenStreamHandle, TrailMcpClient};
use trail_mcp::toolsets::Toolsets;
use trail_mcp::values::*;

pub struct FakeClient {
    pub toolsets: TrailClientResult<Value>,
    pub toolsets_topic: Mutex<Option<ObservedStream>>,
    pub devices: Value,
    pub notice: Mutex<Option<Notice>>,
}

impl Default for FakeClient {
    fn default() -> Self {
        Self {
            toolsets: Ok(json!({ "enabled": ["basic"] })),
            toolsets_topic: Mutex::new(None),
            devices: json!({ "devices": [] }),
            notice: Mutex::new(None),
        }
    }
}

fn unavailable() -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::CapabilityUnavailable,
        "Not part of this test.",
    )
}

fn ended() -> ObservedStream {
    let (sender, stream) = event_stream(Buffering::Unbounded);
    sender.finish();
    stream
}

#[async_trait]
impl TrailMcpClient for FakeClient {
    fn device_session_id(&self) -> Option<String> {
        None
    }

    fn take_daemon_notice(&self) -> Option<Notice> {
        self.notice.lock().unwrap().take()
    }

    async fn daemon_health(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn host_readiness(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn export_diagnostics(
        &self,
        _destination: Option<&Path>,
        _note: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn quit_settings(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_quit_settings(
        &self,
        _keep_in_menu_bar: Option<bool>,
        _devices_on_quit: Option<TrailQuitDevicesPolicy>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_settings(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_capture_settings(
        &self,
        _records_device_sound: Option<bool>,
        _sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn platform_setup(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_platform_setup(
        &self,
        _platform: DevicePlatform,
        _confirm: bool,
        _build: Option<&str>,
        _model: Option<&str>,
        _accepted_licenses: &[String],
        _system_version: Option<&str>,
        _device_name: Option<&str>,
        _components: &[String],
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn platform_setup_license(
        &self,
        _platform: DevicePlatform,
        _id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn cancel_platform_setup(&self, _platform: DevicePlatform) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn toolsets(&self) -> TrailClientResult<Value> {
        self.toolsets.clone()
    }

    async fn set_toolsets(&self, _enabled: &Toolsets) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn devices(&self) -> TrailClientResult<Value> {
        Ok(self.devices.clone())
    }

    async fn start_device(&self, _device_id: &str, _cold_boot: bool) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn stop_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn restart_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn resolve_device_model(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn sessions(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    fn observe_devices(&self) -> ObservedStream {
        ended()
    }

    fn observe_sessions(&self) -> ObservedStream {
        ended()
    }

    fn observe_toolsets(&self) -> ObservedStream {
        self.toolsets_topic
            .lock()
            .unwrap()
            .take()
            .unwrap_or_else(ended)
    }

    fn observe_application_context(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_app_permissions(&self, _device_id: &str, _application_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_camera(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_microphone(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_location_trip(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_location_trip_path(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_device_drivers(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_screen_reader(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_screen_reader_cursor(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_network_condition(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_host_cameras(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_screen_geometry(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_location(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_location_places(&self) -> ObservedStream {
        ended()
    }

    fn observe_microphone_presets(&self, _application_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_deep_links(&self, _application_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_app_data_sources(&self, _device_id: &str, _application_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> ObservedStream {
        ended()
    }

    fn observe_app_data_table(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
        _table: &str,
    ) -> ObservedStream {
        ended()
    }

    fn observe_perception(
        &self,
        _device_id: &str,
        _application_id: &str,
        _interval_milliseconds: Option<i64>,
    ) -> ObservedStream {
        ended()
    }

    fn observe_accessibility_tree(
        &self,
        _device_id: &str,
        _detail: AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[AccessibilityTreeLayer],
        _interval_milliseconds: Option<i64>,
    ) -> ObservedStream {
        ended()
    }

    fn observe_screen_gate(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_fold(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<i64>,
    ) -> ObservedStream {
        ended()
    }

    fn observe_simulator_services(
        &self,
        _device_id: &str,
        _bundle_id: Option<&str>,
    ) -> ObservedStream {
        ended()
    }

    fn observe_accessibility_settings(
        &self,
        _device_id: &str,
        _mode: AccessibilitySettingsReadMode,
    ) -> ObservedStream {
        ended()
    }

    fn observe_react_native(&self, _device_id: &str, _application_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_network_traffic(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_biometric_enrollment(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_applications(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_regional(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_rotation_lock(&self, _device_id: &str) -> ObservedStream {
        ended()
    }

    fn observe_captures(&self) -> ObservedStream {
        ended()
    }

    fn observe_command_link(&self) -> ObservedStream {
        ended()
    }

    fn command_link_report(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    fn change_command_link(&self, _action: TrailCommandLinkAction) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn probe_session(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn screen_info(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_screen_image(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn protected_screen_result(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn forget_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn delete_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn use_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn release_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn take_over_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn device_control(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn release_device_control(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_physical_device_preferences(
        &self,
        _preferences: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_perception_snapshot(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_agent_perception_snapshot(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_agent_perception_snapshot_including(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _include: &[PerceptionLayer],
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn perform_input(
        &self,
        _device_id: &str,
        _action: Value,
        _action_id: Option<&str>,
        _completion: Value,
        _scroll_into_view: bool,
        _expect_screen_reader: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn perform_agent_input(
        &self,
        _device_id: &str,
        _action: Value,
        _action_id: Option<&str>,
        _completion: Value,
        _scroll_into_view: bool,
        _expect_screen_reader: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn screen_reader_state(
        &self,
        _device_id: &str,
        _enabled: Option<bool>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_screen_reader_speech_rate(
        &self,
        _device_id: &str,
        _value: f64,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_screen_reader_caption_panel(
        &self,
        _device_id: &str,
        _shown: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn regional_settings(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn apply_regional_changes(
        &self,
        _device_id: &str,
        _changes: Value,
        _relaunch_arguments: &[String],
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn preview_regional_changes(
        &self,
        _device_id: &str,
        _changes: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn perform_screen_reader_command(
        &self,
        _device_id: &str,
        _command: ScreenReaderCommand,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn move_screen_reader_cursor(
        &self,
        _device_id: &str,
        _target: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_screen_reader(
        &self,
        _device_id: &str,
        _read: ScreenReaderReadKind,
        _since: Option<u64>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn scroll_agent(&self, _device_id: &str, _request: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn wait_for_synchronization(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _policy: Value,
        _baseline: Option<Value>,
        _visual_baseline: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn wait_for_agent_synchronization(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _policy: Value,
        _baseline: Option<Value>,
        _visual_baseline: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn wait_for_agent_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: Value,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: u64,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn open_screen_stream_probe(
        &self,
        _device_id: &str,
    ) -> TrailClientResult<Box<dyn ScreenStreamHandle>> {
        Err(unavailable())
    }

    async fn run_action_batch(
        &self,
        _device_id: &str,
        _steps: &[Value],
        _secrets: &BTreeMap<String, String>,
        _batch_id: &str,
        _agent_evidence: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_action_batch(&self, _batch_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn assert_element(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _condition: Value,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: Option<u64>,
        _agent_evidence: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn tool_capabilities(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_log_backfill(
        &self,
        _device_id: &str,
        _scope: LogBackfillScope,
        _application_id: Option<&str>,
        _limit: i64,
        _lookback_seconds: i64,
        _source: Option<LogSource>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn export_log_archive(
        &self,
        _device_id: &str,
        _lookback_seconds: Option<i64>,
        _destination_directory: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn sample_performance(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _process_id: Option<i64>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn list_app_data_sources(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_app_data_content(
        &self,
        _device_id: &str,
        _application_id: &str,
        _source_id: &str,
    ) -> TrailClientResult<Value> {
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
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_accessibility_tree(
        &self,
        _device_id: &str,
        _detail: AccessibilityTreeDetail,
        _application_id: Option<&str>,
        _include: &[AccessibilityTreeLayer],
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn accessibility_hit_test(
        &self,
        _device_id: &str,
        _point: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn accessibility_settings(
        &self,
        _device_id: &str,
        _mode: AccessibilitySettingsReadMode,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn apply_accessibility_setting(
        &self,
        _device_id: &str,
        _key: Value,
        _value: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn restore_accessibility_settings(
        &self,
        _device_id: &str,
        _settings: &[Value],
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn restart_accessibility_service(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_location(
        &self,
        _device_id: &str,
        _latitude: f64,
        _longitude: f64,
        _place: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn clear_location(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn current_location(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn location_places(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn save_location_place(
        &self,
        _id: Option<&str>,
        _name: &str,
        _detail: Option<&str>,
        _coordinates: Value,
        _place_id: Option<&str>,
        _pinned: Option<bool>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_location_place_pinned(
        &self,
        _id: &str,
        _pinned: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn search_location_places(
        &self,
        _query: &str,
        _device_id: Option<&str>,
        _limit: Option<i64>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn delete_location_place(&self, _id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_location_trip(
        &self,
        _device_id: &str,
        _destination: Value,
        _mode: LocationTravelMode,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn location_trip(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn control_location_trip(
        &self,
        _device_id: &str,
        _action: Value,
        _mode: Option<LocationTravelMode>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn device_fold(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_device_fold(
        &self,
        _device_id: &str,
        _target: Value,
        _orientation: Option<DevicePhysicalOrientation>,
        _sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_device_orientation(
        &self,
        _device_id: &str,
        _orientation: DevicePhysicalOrientation,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn device_rotation_lock(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_device_rotation_lock(
        &self,
        _device_id: &str,
        _automatic: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_physical_device_pairing(
        &self,
        _platform: DevicePlatform,
        _method: PhysicalDevicePairingMethod,
        _code: Option<&str>,
        _address: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn physical_device_pairing(&self, _id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn cancel_physical_device_pairing(&self, _id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn connect_physical_device(
        &self,
        _platform: DevicePlatform,
        _address: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn disconnect_physical_device(
        &self,
        _platform: DevicePlatform,
        _address: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn disconnect_device_wifi(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn use_device_over_wifi(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        Err(unavailable())
    }

    fn observe_device_pairings(&self) -> ObservedStream {
        ended()
    }

    async fn present_device(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn diagnose_device_frame(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn repair_device_frame(
        &self,
        _device_id: &str,
        _confirm: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_capture(
        &self,
        _device_id: &str,
        _kind: Value,
        _application_id: Option<&str>,
        _device_sound: Option<bool>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn stop_capture(&self, _capture_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn list_captures(
        &self,
        _device_id: Option<&str>,
        _kind: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn export_capture(
        &self,
        _reference: &CaptureReference,
        _options: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_capture(&self, _reference: &CaptureReference) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn import_capture(&self, _path: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn delete_captures(&self, _capture_ids: &[String]) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn list_crashes(&self, _query: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_crash(
        &self,
        _reference: &str,
        _detail: Value,
        _wait: Option<Value>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn simulator_profile_catalog(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn perform_remote_access(&self, _action: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn network_sharing(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_network_sharing(&self, _change: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn simulator_profile(
        &self,
        _device_id: Option<&str>,
        _bundle_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn change_simulator_profile(
        &self,
        _change: Value,
        _device_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn measure_simulator_profile(
        &self,
        _device_id: &str,
        _top_count: i64,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn list_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_app_permission(
        &self,
        _device_id: &str,
        _bundle_id: &str,
        _kind: PermissionKind,
        _status: PermissionStatus,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn reset_app_permissions(
        &self,
        _device_id: &str,
        _bundle_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn detect_biometric_prompt(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn biometric_enrollment(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_biometric_enrollment(
        &self,
        _device_id: &str,
        _enrolled: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn respond_to_biometric_prompt(
        &self,
        _device_id: &str,
        _outcome: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_clipboard(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn validate_scenario(&self, _source: &str, _file_name: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_scenario_run(
        &self,
        _device_id: &str,
        _source: &str,
        _file_name: &str,
        _environment: &BTreeMap<String, String>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_scenario_run(&self, _selector: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn cancel_scenario_run(&self, _selector: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn scenario_schema(&self) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn follow_scenario_run(
        &self,
        _device_id: &str,
        _run_id: &str,
        _deadline: Option<Value>,
        _progress: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn write_clipboard(&self, _device_id: &str, _text: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn configure_network_proxy(
        &self,
        _device_id: &str,
        _configuration: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn clear_network_proxy(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn probe_network_proxy(
        &self,
        _device_id: &str,
        _traffic_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn start_network_traffic(
        &self,
        _device_id: &str,
        _application_id: &str,
        _traffic_id: Option<&str>,
        _relaunch: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn network_traffic_state(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn react_native_status(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn reconnect_react_native(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn stop_network_traffic(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_network_flow_body(
        &self,
        _traffic_id: &str,
        _flow_id: &str,
        _direction: NetworkBodyDirection,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn export_network_har(&self, _traffic_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn network_condition_state(&self, _traffic_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn apply_network_condition(
        &self,
        _traffic_id: &str,
        _condition: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn clear_network_condition(&self, _traffic_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn reconcile_network_condition(&self, _traffic_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn query_network_flows(
        &self,
        _device_id: Option<&str>,
        _traffic_id: &str,
        _operation: NetworkFlowQueryOperation,
        _flow_id: Option<&str>,
        _limit: i64,
        _filter: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn microphone(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_microphone(
        &self,
        _selection: Value,
        _device_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn describe_camera(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn set_camera_source(
        &self,
        _device_id: &str,
        _selection: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn clear_camera(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn camera_runtime_health(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn restart_camera_runtime(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn release_camera_runtime(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn confirm_camera_active(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn capture_camera_preview(
        &self,
        _device_id: &str,
        _max_width: Option<i64>,
        _format: CameraPreviewFormat,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn read_camera_codes(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn host_cameras(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn list_applications(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn application_context(&self, _device_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn select_application(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn install_application(
        &self,
        _device_id: &str,
        _bundle_url: &Path,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn uninstall_application(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn launch_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _options: Value,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn activate_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn terminate_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn reset_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn clear_application_data(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn application_details(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _include_data_size: bool,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn export_application(
        &self,
        _device_id: &str,
        _application_id: Option<&str>,
        _destination: &Path,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn open_url(&self, _device_id: &str, _url: &Path) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn application_icon_image(
        &self,
        _device_id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn microphone_presets(&self, _application_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn save_microphone_preset(&self, _preset: Value) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn delete_microphone_preset(
        &self,
        _id: &str,
        _application_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn saved_deep_links(&self, _application_id: &str) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn save_deep_link(
        &self,
        _application_id: &str,
        _name: &str,
        _url: &Path,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }

    async fn delete_saved_deep_link(
        &self,
        _application_id: &str,
        _link_id: &str,
    ) -> TrailClientResult<Value> {
        Err(unavailable())
    }
}
