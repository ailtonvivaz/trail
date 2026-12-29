//! The daemon's own settings: quit behavior, capture sound, the enabled toolsets and the web mirror.

use trail_api as api;
use trail_daemon_services::{
    CaptureSettingsState, QuitDevicesPolicy, QuitSettings, ToolsetSettings, WebMirrorIssue, WebMirrorSnapshot,
};
use trail_device::SystemAudioPermission;

use crate::core::metadata;

same_names!(pub fn quit_devices_policy(api::QuitDevicesPolicy) -> QuitDevicesPolicy {
    Ask, ShutDown, KeepRunning,
});
same_names!(pub fn quit_devices_policy_wire(QuitDevicesPolicy) -> api::QuitDevicesPolicy {
    Ask, ShutDown, KeepRunning,
});
same_names!(fn audio_permission(SystemAudioPermission) -> api::SystemAudioPermission {
    Granted, Denied, NotDetermined,
});

same_names!(fn web_mirror_issue(WebMirrorIssue) -> api::WebMirrorStatusIssue {
    PortUnavailable,
});

/// `/v0/web-mirror` and the `webMirror` topic.
pub fn web_mirror_status_response(
    snapshot: &WebMirrorSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::WebMirrorStatus {
    api::WebMirrorStatus {
        enabled: snapshot.enabled,
        listening: snapshot.listening,
        issue: snapshot.issue().map(web_mirror_issue),
        port: i64::from(snapshot.port),
        url: snapshot.url(),
        metadata: metadata(correlation_id, version),
    }
}

/// `/v0/quit-settings` and the `quitSettings` topic.
pub fn quit_settings_response(
    settings: &QuitSettings,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::QuitSettingsResponse {
    api::QuitSettingsResponse {
        keep_in_menu_bar: settings.keep_in_menu_bar,
        devices_on_quit: quit_devices_policy_wire(settings.devices_on_quit),
        metadata: metadata(correlation_id, version),
    }
}

/// `/v0/capture-settings` and the `captureSettings` topic.
pub fn capture_settings_response(
    state: &CaptureSettingsState,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::CaptureSettings {
    api::CaptureSettings {
        records_device_sound: state.settings.records_device_sound,
        sound_reminder_suppressed: state.settings.sound_reminder_suppressed,
        system_audio_permission: audio_permission(state.system_audio_permission),
        metadata: metadata(correlation_id, version),
    }
}

/// `/v0/toolsets` and the `toolsets` topic.
pub fn toolsets_response(
    settings: &ToolsetSettings,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ToolsetsResponse {
    api::ToolsetsResponse { enabled: settings.ordered_ids(), metadata: metadata(correlation_id, version) }
}
