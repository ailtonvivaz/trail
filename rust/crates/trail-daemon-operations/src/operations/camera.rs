//! What a device's camera shows, and the Mac's cameras it can be given.

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_runtime::SessionOwnerRequest;
use trail_tools::{
    CameraPreviewFormat, CameraPreviewRequest, CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection,
};

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

operations! {
    "describeCamera" => describe,
    "captureCameraPreview" => preview,
    "readCameraCodes" => codes,
    "listHostCameras" => host_cameras,
    "setCameraSource" => set_source,
    "confirmCameraActive" => confirm,
    "clearCamera" => clear,
    "getCameraRuntimeHealth" => health,
    "restartCameraRuntime" => restart,
    "releaseCameraRuntime" => release,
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

async fn set_source(call: Call) -> OperationResult {
    let request: api::CameraSetSourceRequest = call.body()?;
    let kind = match request.source.kind {
        api::CameraSourceKind::Image => CameraSourceKind::Image,
        api::CameraSourceKind::Video => CameraSourceKind::Video,
        api::CameraSourceKind::Webcam => CameraSourceKind::Webcam,
        api::CameraSourceKind::Pattern => CameraSourceKind::Pattern,
        api::CameraSourceKind::Blue => CameraSourceKind::Blue,
        api::CameraSourceKind::Red => CameraSourceKind::Red,
    };
    let fit = match request.source.fit {
        api::CameraSourceFit::Contain => CameraSourceFit::Contain,
        api::CameraSourceFit::Cover => CameraSourceFit::Cover,
    };
    let source = CameraSource::new(kind, request.source.path, request.source.webcam_id, fit, request.source.mirror)?;
    let selection = CameraSourceSelection::new(source, request.application_id)?.with_qr(request.qr)?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.camera.set")
        .await?;
    let result = call.application().set_camera_source(&device_id, selection, owner).await?;
    OperationReply::json(&trail_wire::camera_mutation(&result, call.correlation_id(), call.version())?)
}

/// The device and owner of a request that names only them.
async fn target(call: &Call, operation: &str) -> Result<(DeviceId, SessionOwnerRequest), OperationFailure> {
    let request: api::CameraDeviceRequest = call.body()?;
    Ok(call.device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, operation).await?)
}

async fn confirm(call: Call) -> OperationResult {
    let (device_id, owner) = target(&call, "tools.camera.confirm").await?;
    let result = call.application().confirm_camera_active(&device_id, owner).await?;
    OperationReply::json(&trail_wire::camera_activation_confirmation(&result, call.correlation_id(), call.version())?)
}

async fn clear(call: Call) -> OperationResult {
    let (device_id, owner) = target(&call, "tools.camera.clear").await?;
    let result = call.application().clear_camera(&device_id, owner).await?;
    OperationReply::json(&trail_wire::camera_mutation(&result, call.correlation_id(), call.version())?)
}

async fn health(call: Call) -> OperationResult {
    let (device_id, owner) = target(&call, "tools.camera.health").await?;
    let result = call.application().camera_runtime_health(&device_id, owner).await?;
    OperationReply::json(&trail_wire::camera_runtime_health(&result, call.correlation_id(), call.version())?)
}

async fn restart(call: Call) -> OperationResult {
    let (device_id, owner) = target(&call, "tools.camera.restart").await?;
    let result = call.application().restart_camera_runtime(&device_id, owner).await?;
    OperationReply::json(&trail_wire::camera_mutation(&result, call.correlation_id(), call.version())?)
}

async fn release(call: Call) -> OperationResult {
    let (device_id, owner) = target(&call, "tools.camera.release").await?;
    let result = call.application().release_camera_runtime(&device_id, owner).await?;
    OperationReply::json(&trail_wire::camera_mutation(&result, call.correlation_id(), call.version())?)
}
