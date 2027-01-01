//! Toolsets in the MCP server: which published tools belong to which [`TrailToolset`] and the text
//! the model reads about them.

use std::collections::{BTreeSet, HashSet};

use trail_client_models::TrailToolsetSettings;

use crate::values::TrailToolset;

/// What to do about a toolset that is off: the same sentence in the instructions, `list_toolsets`,
/// `list_capabilities` and the error of a call to a tool whose toolset is off.
pub const HOW_TO_ENABLE: &str = "Call set_toolsets (enable: [ids]) when the task needs one, without asking: it lasts for this session. The CLI (`trail <area> …`) always has every command.";

/// What happens after `set_toolsets`.
pub const RELOAD_NOTE: &str = "The tool list reloads in clients that support list_changed (Claude Code); in another one use the CLI, which has every command.";

/// What a session whose toolsets are fixed by `trail mcp --toolset` says instead of [`HOW_TO_ENABLE`].
pub const PINNED_NOTE: &str = "This session's toolsets are fixed by `trail mcp --toolset`; the CLI (`trail <area> …`) has every command. set_toolsets with save: true only changes the setting other sessions start with.";

/// What a session says about the toolsets that are off in it.
pub fn guidance(pinned: bool) -> &'static str {
    if pinned { PINNED_NOTE } else { HOW_TO_ENABLE }
}

/// The instructions line when the daemon did not answer at start: the session publishes `basic` and
/// catches up when it answers, so nothing is claimed off.
pub const UNKNOWN_LINE: &str = "Trail could not read the toolsets at start: this session publishes basic until it does, and the tool list reloads then. list_toolsets shows what is on now.";

/// The enabled toolsets, ordered as [`TrailToolset::ALL`].
pub type Toolsets = BTreeSet<TrailToolset>;

/// What a client assumes before its first reading of the daemon's setting: only `basic`.
pub fn default_toolsets() -> Toolsets {
    Toolsets::from([TrailToolset::Basic])
}

/// The enabled toolsets of the settings, as this server names them.
pub fn enabled_toolsets(settings: &TrailToolsetSettings) -> Toolsets {
    settings.enabled.iter().filter_map(|toolset| TrailToolset::from_raw(toolset.as_str())).collect()
}

/// The ids, for messages.
pub fn ids() -> String {
    TrailToolset::ALL.iter().map(|toolset| toolset.as_str()).collect::<Vec<_>>().join(", ")
}

/// The instructions line for the toolsets that are off in a session; `None` when none is.
pub fn off_line(enabled: &Toolsets, pinned: bool) -> Option<String> {
    let off: Vec<String> = TrailToolset::ALL
        .iter()
        .filter(|toolset| !enabled.contains(toolset) && **toolset != TrailToolset::Basic)
        .map(|toolset| format!("{} ({})", toolset.as_str(), toolset.summary()))
        .collect();
    if off.is_empty() {
        return None;
    }
    Some(format!("Toolsets off in this session, their tools are not listed: {}. {}", off.join("; "), guidance(pinned)))
}

/// The toolset a tool belongs to; every published tool is in exactly one.
pub fn toolset_containing(tool_name: &str) -> Option<TrailToolset> {
    TrailToolset::ALL.iter().copied().find(|toolset| toolset.tool_names().contains(&tool_name))
}

/// Android wireless pairing is not offered: its tools are published only while it is.
pub const ANDROID_WIRELESS_PAIRING: bool = false;

impl TrailToolset {
    /// One English line: what the toolset adds. Shown in the server instructions, `list_toolsets`
    /// and `list_capabilities`.
    pub fn summary(self) -> &'static str {
        match self {
            Self::Basic => {
                "the loop (snapshot, gestures, waits, batches, assertions, screenshot), devices and apps; always on"
            }
            Self::Device => {
                "sessions, ownership, iPhone setup, wireless, fold, rotation, permissions, simulated pushes, notifications, biometrics, region, accessibility, erase/export app"
            }
            Self::Inspector => "accessibility tree, app data, deep links, clipboard",
            Self::ScreenReader => "screen reader: read and drive VoiceOver/TalkBack",
            Self::LocationCamera => {
                "simulated location, place search, trips, saved places, camera and microphone sources, sound output"
            }
            Self::Network => "proxy, traffic, flows, network conditions, network sharing, React Native",
            Self::Logs => "app logs, crashes, performance, waits for state changes",
            Self::Capture => {
                "full-page screenshots, videos with device sound, the capture library and its settings, scenarios"
            }
            Self::Advanced => {
                "Trail itself: daemon, doctor, platform setup and optional components, diagnostics, quit settings, web mirror, stream, remote access, command link, Simulator services"
            }
        }
    }

    /// The published tools of this toolset, in listing order.
    pub fn tool_names(self) -> Vec<&'static str> {
        match self {
            Self::Basic => vec![
                "snapshot",
                "tap",
                "double_tap",
                "long_press",
                "swipe",
                "drag",
                "pinch",
                "type_text",
                "fill",
                "clear_text",
                "press_key",
                "press_button",
                "go_home",
                "go_back",
                "open_app_switcher",
                "shake",
                "scroll",
                "wait_for_screen_change",
                "wait_for_settled",
                "wait_for_element",
                "run_batch",
                "get_batch",
                "assert_element",
                "take_screenshot",
                "list_devices",
                "start_device",
                "stop_device",
                "use_device",
                "get_screen",
                "list_apps",
                "get_app",
                "launch_app",
                "terminate_app",
                "install_app",
                "open_url",
                "select_app",
                "list_capabilities",
                "list_toolsets",
                "set_toolsets",
            ],
            Self::Device => {
                let mut names = vec![
                    "list_sessions",
                    "probe_session",
                    "send_push",
                    "open_notifications",
                    "prepare_device",
                    "release_device",
                    "take_over_device",
                    "get_device_control",
                    "release_device_control",
                    "forget_device",
                    "delete_device",
                    "open_instance",
                    "list_instances",
                    "get_instance",
                    "discard_instance",
                    "get_device_preferences",
                    "set_device_preferences",
                    "get_device_model",
                    "get_device_frame",
                    "repair_device_frame",
                    "show_device",
                    "get_fold",
                    "set_fold",
                    "rotate_device",
                    "get_rotation_lock",
                    "set_rotation_lock",
                    "connect_device",
                ];
                if ANDROID_WIRELESS_PAIRING {
                    names.extend(["get_pairing", "cancel_pairing"]);
                }
                names.extend([
                    "disconnect_device",
                    "restart_adb_server",
                    "erase_app",
                    "export_app",
                    "list_permissions",
                    "set_permission",
                    "reset_permissions",
                    "get_biometrics",
                    "set_biometric_enrollment",
                    "respond_biometric_prompt",
                    "get_regional_settings",
                    "set_regional_settings",
                    "get_accessibility_settings",
                    "set_accessibility_settings",
                    "restart_accessibility_service",
                ]);
                names
            }
            Self::Inspector => vec![
                "get_accessibility_tree",
                "get_app_data",
                "list_deep_links",
                "save_deep_link",
                "delete_deep_link",
                "get_clipboard",
                "set_clipboard",
            ],
            Self::ScreenReader => vec!["get_screen_reader", "set_screen_reader", "perform_screen_reader_action"],
            Self::LocationCamera => vec![
                "get_location",
                "set_location",
                "save_location_place",
                "delete_location_place",
                "control_location_trip",
                "get_camera",
                "set_camera_source",
                "reset_camera_runtime",
                "confirm_camera_active",
                "get_microphone",
                "set_microphone",
                "get_sound_output",
                "set_sound_output",
                "list_microphone_presets",
                "save_microphone_preset",
                "delete_microphone_preset",
            ],
            Self::Network => vec![
                "get_network_proxy",
                "set_network_proxy",
                "get_network_traffic",
                "set_network_traffic",
                "list_network_flows",
                "export_network_flows",
                "get_network_condition",
                "set_network_condition",
                "get_network_sharing",
                "set_network_sharing",
                "invite_network_sharing_device",
                "disable_network_sharing",
                "get_react_native",
                "connect_react_native",
            ],
            Self::Logs => vec![
                "get_logs",
                "export_logs",
                "list_crashes",
                "get_crash",
                "sample_performance",
                "wait_for_state_change",
            ],
            Self::Capture => vec![
                "list_captures",
                "get_capture",
                "capture_screen",
                "take_full_page_screenshot",
                "transfer_capture",
                "delete_capture",
                "get_capture_settings",
                "set_capture_settings",
                "get_scenario",
                "run_scenario",
                "cancel_scenario",
            ],
            Self::Advanced => vec![
                "get_daemon_status",
                "run_doctor",
                "get_platform_setup",
                "start_platform_setup",
                "cancel_platform_setup",
                "remove_platform_component",
                "export_diagnostics",
                "get_quit_settings",
                "set_quit_settings",
                "get_web",
                "set_web",
                "probe_stream",
                "get_remote_access",
                "enable_remote_access",
                "pair_remote_client",
                "disable_remote_access",
                "remove_remote_client",
                "get_command_link",
                "set_command_link",
                "get_simulator_services",
                "set_simulator_services",
                "restore_simulator_services",
            ],
        }
    }
}

/// The toolsets of one MCP session. They differ from the saved setting once the session changed them
/// for itself, and in a pinned session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrailMcpSessionToolsets {
    pub enabled: Toolsets,
    /// Fixed by `trail mcp --toolset`: neither the saved setting nor the session changes them.
    pub pinned: bool,
}

/// Names that must be in no more than one toolset.
pub fn all_tool_names() -> HashSet<&'static str> {
    TrailToolset::ALL.iter().flat_map(|toolset| toolset.tool_names()).collect()
}
