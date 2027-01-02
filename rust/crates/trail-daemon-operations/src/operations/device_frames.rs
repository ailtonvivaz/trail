//! The screen's geometry and image, and the shell and model drawn around it.

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getScreenInfo" => screen_info,
    "captureScreenImage" => screen_image,
    "resolveDeviceFrame" => resolve,
    "readDeviceFrameAsset" => asset,
    "diagnoseDeviceFrame" => diagnose,
    "repairDeviceFrame" => repair,
    "resolveDeviceModel" => model,
    "readDeviceModelAsset" => model_asset,
}

async fn screen_info(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "screen.info")?;
    let info = call.application().get_screen_info(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::screen_info(&info, call.correlation_id(), call.version())?)
}

async fn screen_image(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "screen.image")?;
    let capture = call.application().capture_screenshot(&device_id, &owner).await?;
    let headers = trail_wire::screenshot_headers(&capture, call.correlation_id(), call.version())?;
    Ok(OperationReply::bytes("image/png", headers, capture.png.to_vec()))
}

async fn resolve(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    // A stopped device has its shell too: a device never started must not be left without one.
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "device-frame.resolve")?;
    let resolution = call.application().resolve_device_frame(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::device_frame(&resolution, call.correlation_id(), call.version())?)
}

async fn asset(call: Call) -> OperationResult {
    let request: api::DeviceFrameAssetRequest = call.body()?;
    // Validates who calls without acquiring a Session. Asset reads are cache-only and must not
    // revive a stopped device or invoke a platform provider.
    call.owner(request.client_kind, &request.client_instance_id, "device-frame.asset")?;
    let device_id = DeviceId::parse(&request.device_id)?;
    device_id.check_access(call.through_remote())?;
    let asset = call.application().read_device_frame_asset(&device_id, &request.revision, &request.sha256)?;
    if !["image/png", "image/jpeg", "image/webp", "image/svg+xml", "image/avif"].contains(&asset.content_type.as_str())
    {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The cached device frame asset has an unsupported content type.",
        )
        .into());
    }
    let headers = trail_wire::device_frame_asset_headers(&asset, call.version())?;
    Ok(OperationReply::bytes(asset.content_type, headers, asset.data))
}

async fn diagnose(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let diagnosis = call.application().diagnose_device_frame(&device_id).await?;
    OperationReply::json(&trail_wire::device_shell_frame_diagnosis_response(
        &diagnosis,
        call.correlation_id(),
        call.version(),
    ))
}

async fn repair(call: Call) -> OperationResult {
    let request: api::DeviceShellFrameRepairRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let result = call.application().repair_device_frame(&device_id, request.confirm.unwrap_or(false)).await?;
    OperationReply::json(&trail_wire::device_shell_frame_repair_response(
        &result,
        call.correlation_id(),
        call.version(),
    ))
}

async fn model(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "device-model.resolve")?;
    let resolution = call.application().resolve_device_model(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::device_model(&resolution, call.correlation_id(), call.version()))
}

async fn model_asset(call: Call) -> OperationResult {
    let request: api::DeviceModelAssetRequest = call.body()?;
    // Validates who calls without acquiring a Session: a chunk read only touches the file the
    // store resolved and never revives a device or calls a provider.
    call.owner(request.client_kind, &request.client_instance_id, "device-model.asset")?;
    let device_id = DeviceId::parse(&request.device_id)?;
    device_id.check_access(call.through_remote())?;
    let chunk =
        call.application().read_device_model_chunk(&device_id, &request.sha256, request.offset, request.length)?;
    let headers = trail_wire::device_model_chunk_headers(&chunk, call.version());
    Ok(OperationReply::bytes("application/octet-stream", headers, chunk.data))
}
