//! What a device's camera shows, and the Mac's cameras it can be given.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};
use trail_tools::{CameraPreviewFormat, CameraPreviewRequest};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "describeCamera" => describe,
    "captureCameraPreview" => preview,
    "readCameraCodes" => codes,
    "listHostCameras" => host_cameras,
}

async fn describe(call: Call) -> OperationResult {
    let request: api::CameraDeviceRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.camera.describe")
        .await?;
    let result = call.application().describe_camera(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::camera_description(&result, call.correlation_id(), call.version())?)
}

async fn preview(call: Call) -> OperationResult {
    let request: api::CameraPreviewRequest = call.body()?;
    let format = CameraPreviewFormat::from_raw(request.format.as_str())
        .ok_or_else(|| TrailError::new(TrailErrorCode::InvalidArgument, "Camera preview format is invalid."))?;
    let device_id = call.device(&request.device_id).await?;
    let preview = CameraPreviewRequest::new(request.max_width, format)?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.camera.preview")?;
    let result = call.application().capture_camera_preview(&device_id, &preview, &owner).await?;
    let Some(frame) = &result.frame else {
        let headers = trail_wire::camera_preview_no_content_headers(&result, call.correlation_id(), call.version())?;
        return Ok(OperationReply { headers, ..OperationReply::no_content() });
    };
    let headers = trail_wire::camera_preview_headers(&result, call.correlation_id(), call.version())?;
    let content_type = match frame.format {
        CameraPreviewFormat::Png => "image/png",
        CameraPreviewFormat::Jpeg => "image/jpeg",
    };
    Ok(OperationReply::bytes(content_type, headers, frame.data.clone()))
}

async fn codes(call: Call) -> OperationResult {
    let request: api::CameraDeviceRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.camera.codes")
        .await?;
    let result = call.application().read_camera_codes(&device_id, &owner).await?;
    let mut reply = OperationReply::json(&trail_wire::camera_codes(&result, call.correlation_id(), call.version())?)?;
    reply.headers.push(("Cache-Control", "no-store".to_owned()));
    Ok(reply)
}

async fn host_cameras(call: Call) -> OperationResult {
    let request: api::CameraDeviceRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.camera.host-catalog",
        )
        .await?;
    let result = call.application().list_host_cameras(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::host_camera_catalog(
        &result.device_id,
        &result.session_id,
        result.generation,
        &result.catalog,
        call.correlation_id(),
        call.version(),
    )?)
}
