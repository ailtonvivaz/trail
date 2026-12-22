//! What assistive technology sees, the device's accessibility settings and its screen reader.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::{ScreenReaderReadResult, ScreenReaderStateChange};
use trail_runtime::NormalizedPoint;
use trail_tools::{ScreenReaderOperation, ScreenReaderSpeechMark};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "captureAccessibilityTree" => tree,
    "accessibilityHitTest" => hit_test,
    "readAccessibilitySettings" => read_settings,
    "applyAccessibilitySetting" => apply_setting,
    "restoreAccessibilitySettings" => restore_settings,
    "restartAccessibilityService" => restart_service,
    "screenReaderState" => screen_reader_state,
    "screenReaderCommand" => screen_reader_command,
    "screenReaderRead" => screen_reader_read,
}

async fn tree(call: Call) -> OperationResult {
    let request: api::AccessibilityTreeRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let options = trail_wire::accessibility_tree_options(&request)?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.accessibility.tree")?;
    let result = call.application().capture_accessibility_tree(&device_id, &options, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_tree(&result, call.correlation_id(), call.version())?)
}

async fn hit_test(call: Call) -> OperationResult {
    let request: api::AccessibilityHitTestRequest = call.body()?;
    let point = NormalizedPoint::new(request.point.x, request.point.y)?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.accessibility.hit-test",
        )
        .await?;
    let result = call.application().accessibility_hit_test(&device_id, point, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_hit_test(&result, call.correlation_id(), call.version())?)
}

async fn read_settings(call: Call) -> OperationResult {
    let request: api::AccessibilitySettingsRequest = call.body()?;
    let mode = trail_wire::accessibility_settings_read_mode(request.mode);
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.accessibility.settings.read",
        )
        .await?;
    let result = call.application().read_accessibility_settings(&device_id, mode, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_settings(&result, call.correlation_id(), call.version())?)
}

async fn apply_setting(call: Call) -> OperationResult {
    let request: api::AccessibilitySettingMutationRequest = call.body()?;
    let key = trail_wire::accessibility_setting_key(request.key);
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.accessibility.settings.set",
        )
        .await?;
    let result = call.application().apply_accessibility_setting(&device_id, key, &request.value, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_setting_mutation(&result, call.correlation_id(), call.version())?)
}

async fn restore_settings(call: Call) -> OperationResult {
    let request: api::AccessibilitySettingsRestoreRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let settings =
        request.settings.iter().map(trail_wire::accessibility_setting_state).collect::<Result<Vec<_>, _>>()?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.accessibility.settings.restore")?;
    let result = call.application().restore_accessibility_settings(&device_id, &settings, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_settings(&result, call.correlation_id(), call.version())?)
}

async fn restart_service(call: Call) -> OperationResult {
    let request: api::AccessibilityServiceRestartRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.accessibility.service.restart",
        )
        .await?;
    let result = call.application().restart_accessibility_service(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::accessibility_service_restart(&result, call.correlation_id(), call.version())?)
}

async fn screen_reader_state(call: Call) -> OperationResult {
    let request: api::ScreenReaderStateRequest = call.body()?;
    let operation = if request.caption_panel.is_some() {
        ScreenReaderOperation::CAPTION_PANEL_SET
    } else if request.speech_rate.is_some() {
        ScreenReaderOperation::SPEECH_RATE_SET
    } else if request.enabled.is_none() {
        "state"
    } else {
        "set"
    };
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            format!("tools.screenReader.{operation}"),
        )
        .await?;
    let change = ScreenReaderStateChange {
        enabled: request.enabled,
        speech_rate: request.speech_rate,
        caption_panel: request.caption_panel,
    };
    let result = call.application().screen_reader_state(&device_id, change, &owner).await?;
    OperationReply::json(&trail_wire::screen_reader_state_response(&result, call.correlation_id(), call.version())?)
}

async fn screen_reader_command(call: Call) -> OperationResult {
    let request: api::ScreenReaderCommandRequest = call.body()?;
    let move_to = request.move_to.as_ref().map(trail_wire::screen_reader_cursor_target).transpose()?;
    if request.command.is_some() == move_to.is_some() {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Send exactly one of `command` or `moveTo`.")
            .detail("field", "command")
            .into());
    }
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.screenReader.command",
        )
        .await?;
    let command = request.command.map(trail_wire::screen_reader_command);
    let result = call.application().screen_reader_command(&device_id, command, move_to.as_ref(), &owner).await?;
    OperationReply::json(&trail_wire::screen_reader_command_response(&result, call.correlation_id(), call.version())?)
}

async fn screen_reader_read(call: Call) -> OperationResult {
    let request: api::ScreenReaderReadRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.screenReader.read",
        )
        .await?;
    let since = request.since.map(|mark| ScreenReaderSpeechMark::new(mark.max(0).unsigned_abs()));
    let read = request.read.as_str();
    let result = call.application().screen_reader_read(&device_id, read, since.as_ref(), &owner).await?;
    OperationReply::json(&screen_reader_read_response(&result, call.correlation_id(), call.version())?)
}

/// What a read of the screen reader answers on the wire.
pub fn screen_reader_read_response(
    result: &ScreenReaderReadResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderReadResponse> {
    match result {
        ScreenReaderReadResult::Cursor(cursor) => {
            trail_wire::screen_reader_cursor_read(cursor, correlation_id, version)
        }
        ScreenReaderReadResult::Speech(speech) => {
            trail_wire::screen_reader_speech_read(speech, correlation_id, version)
        }
        ScreenReaderReadResult::Announcements(announcements) => {
            trail_wire::screen_reader_announcements_read(announcements, correlation_id, version)
        }
    }
}
