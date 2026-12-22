//! The daemon's own settings: what quitting does, the sound of Captures and the enabled toolsets.

use trail_api as api;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getQuitSettings" => quit_settings,
    "changeQuitSettings" => change_quit_settings,
    "getCaptureSettings" => capture_settings,
    "changeCaptureSettings" => change_capture_settings,
    "getToolsets" => toolsets,
    "setToolsets" => set_toolsets,
}

async fn quit_settings(call: Call) -> OperationResult {
    let settings = call.application().quit_settings().settings();
    OperationReply::json(&trail_wire::quit_settings_response(&settings, call.correlation_id(), call.version()))
}

async fn change_quit_settings(call: Call) -> OperationResult {
    let request: api::QuitSettingsChangeRequest = call.body()?;
    let settings = call
        .application()
        .quit_settings()
        .change(request.keep_in_menu_bar, request.devices_on_quit.map(trail_wire::quit_devices_policy))?;
    OperationReply::json(&trail_wire::quit_settings_response(&settings, call.correlation_id(), call.version()))
}

async fn capture_settings(call: Call) -> OperationResult {
    let state = call.application().capture_settings().state();
    OperationReply::json(&trail_wire::capture_settings_response(&state, call.correlation_id(), call.version()))
}

async fn change_capture_settings(call: Call) -> OperationResult {
    let request: api::CaptureSettingsChange = call.body()?;
    let state = call
        .application()
        .capture_settings()
        .change(request.records_device_sound, request.sound_reminder_suppressed)
        .await?;
    OperationReply::json(&trail_wire::capture_settings_response(&state, call.correlation_id(), call.version()))
}

async fn toolsets(call: Call) -> OperationResult {
    let settings = call.application().toolsets().settings();
    OperationReply::json(&trail_wire::toolsets_response(&settings, call.correlation_id(), call.version()))
}

async fn set_toolsets(call: Call) -> OperationResult {
    let request: api::ToolsetsRequest = call.body()?;
    let settings = call.application().toolsets().replace(&request.enabled)?;
    OperationReply::json(&trail_wire::toolsets_response(&settings, call.correlation_id(), call.version()))
}
