//! What each platform needs before it has a device, and the daemon's setup jobs.

use trail_api as api;
use trail_base::{DevicePlatform, TrailError, TrailErrorCode};
use trail_daemon_application::PlatformSetupStart;

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

operations! {
    "getPlatformSetup" => snapshot,
    "startPlatformSetup" => start,
    "getPlatformSetupLicense" => license,
    "cancelPlatformSetup" => cancel,
    "detectPlatformSetup" => detect,
}

async fn snapshot(call: Call) -> OperationResult {
    let snapshot = call.application().platform_setup().snapshot().await;
    OperationReply::json(&trail_wire::platform_setup_response(&snapshot, call.correlation_id(), call.version()))
}

async fn start(call: Call) -> OperationResult {
    let request: api::PlatformSetupStartRequest = call.body()?;
    let start = PlatformSetupStart {
        platform: trail_wire::device_platform(request.platform),
        confirm: request.confirm,
        build: request.build,
        model: request.model,
        accepted_licenses: request.accepted_licenses.unwrap_or_default(),
        system_version: request.system_version,
        device_name: request.device_name,
        components: request.components.unwrap_or_default(),
    };
    let job = call.application().platform_setup().start(start).await?;
    OperationReply::json(&trail_wire::platform_setup_job_response(&job, call.correlation_id(), call.version()))
}

async fn license(call: Call) -> OperationResult {
    let id = call.path_parameter("id").ok_or(OperationFailure::RequestMismatch)?;
    let platform = call
        .query_item("platform")
        .and_then(|raw| DevicePlatform::ALL.into_iter().find(|platform| platform.as_str() == raw))
        .ok_or_else(|| TrailError::new(TrailErrorCode::InvalidArgument, "The platform is not one Trail knows."))?;
    let text = call.application().platform_setup().license_text(platform, id).await?;
    OperationReply::json(&trail_wire::platform_setup_license_response(id, &text, call.correlation_id(), call.version()))
}

async fn cancel(call: Call) -> OperationResult {
    let request: api::PlatformSetupCancelRequest = call.body()?;
    let platform = trail_wire::device_platform(request.platform);
    let job = call.application().platform_setup().cancel(platform).await;
    OperationReply::json(&trail_wire::platform_setup_cancel_response(
        job.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}

async fn detect(call: Call) -> OperationResult {
    let snapshot = call.application().platform_setup().detect().await;
    OperationReply::json(&trail_wire::platform_setup_response(&snapshot, call.correlation_id(), call.version()))
}
