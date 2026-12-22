//! What Trail sets on a device to test an app: clipboard, biometrics, language and region.

use trail_api as api;
use trail_tools::ClipboardContract;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "readClipboard" => read_clipboard,
    "writeClipboard" => write_clipboard,
    "detectBiometricPrompt" => detect_prompt,
    "getBiometricEnrollment" => enrollment,
    "setBiometricEnrollment" => set_enrollment,
    "respondToBiometricPrompt" => respond_to_prompt,
    "readRegionalSettings" => read_regional,
    "changeRegionalSettings" => change_regional,
}

async fn read_clipboard(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.clipboard.read")
        .await?;
    let result = call.application().read_clipboard(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::clipboard_read(&result, call.correlation_id(), call.version())?)
}

async fn write_clipboard(call: Call) -> OperationResult {
    let request: api::ClipboardWriteRequest = call.body()?;
    ClipboardContract::validate(&request.text)?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.clipboard.write")
        .await?;
    let result = call.application().write_clipboard(&device_id, &request.text, &owner).await?;
    OperationReply::json(&trail_wire::clipboard_write(&result, call.correlation_id(), call.version())?)
}

async fn detect_prompt(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.biometrics.detect-prompt",
        )
        .await?;
    let result = call.application().detect_biometric_prompt(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::biometric_prompt(&result, call.correlation_id(), call.version())?)
}

async fn enrollment(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.biometrics.get-enrollment",
        )
        .await?;
    let result = call.application().get_biometric_enrollment(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::biometric_enrollment(&result, call.correlation_id(), call.version())?)
}

async fn set_enrollment(call: Call) -> OperationResult {
    let request: api::SetBiometricEnrollmentRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.biometrics.set-enrollment",
        )
        .await?;
    let result = call.application().set_biometric_enrollment(&device_id, request.enrolled, &owner).await?;
    OperationReply::json(&trail_wire::biometric_enrollment(&result, call.correlation_id(), call.version())?)
}

async fn respond_to_prompt(call: Call) -> OperationResult {
    let request: api::BiometricMatchRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.biometrics.respond",
        )
        .await?;
    let outcome = trail_wire::biometric_match_outcome(request.outcome);
    let result = call.application().respond_to_biometric_prompt(&device_id, outcome, &owner).await?;
    OperationReply::json(&trail_wire::biometric_match(&result, call.correlation_id(), call.version())?)
}

async fn read_regional(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.regional.get")
        .await?;
    let result = call.application().regional_settings(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::regional_settings_response(&result, call.correlation_id(), call.version())?)
}

async fn change_regional(call: Call) -> OperationResult {
    let request: api::RegionalChangeRequest = call.body()?;
    let changes = trail_wire::regional_changes(&request.changes)?;
    let dry_run = request.dry_run == Some(true);
    let operation = if dry_run { "tools.regional.preview" } else { "tools.regional.set" };
    let (device_id, owner) =
        call.device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, operation).await?;
    let response = if dry_run {
        let preview = call.application().preview_regional_changes(&device_id, &changes, &owner).await?;
        trail_wire::regional_preview_response(&preview, call.correlation_id(), call.version())?
    } else {
        let relaunch_arguments = request.relaunch_arguments.as_deref().unwrap_or_default();
        let applied =
            call.application().apply_regional_changes(&device_id, &changes, relaunch_arguments, &owner).await?;
        trail_wire::regional_change_response(&applied, call.correlation_id(), call.version())?
    };
    OperationReply::json(&response)
}
