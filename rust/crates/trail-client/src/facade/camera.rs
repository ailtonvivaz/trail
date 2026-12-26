//! The camera a simulator or emulator sees: its sources, runtime, preview and codes.

use trail_client_models::{
    CAMERA_PREVIEW_MAXIMUM_BYTES, CameraActivationConfirmationResult, CameraCodesResult, CameraDescriptionResult,
    CameraMutationResult, CameraPreviewFormat, CameraPreviewFrame, CameraPreviewFrameHeaders, CameraPreviewProvenance,
    CameraPreviewRequest, CameraPreviewResult, CameraRuntimeHealthResult, CameraSourceKind, CameraSourceSelection,
    TrailClientKind, TrailProtocolVersion, camera_device_request,
};

use super::{Refusal, mapped, protocol_mismatch, validate_resolved_device_id};
use crate::wire::{BinaryResponse, LONG_REQUEST_TIMEOUT, unreachable_daemon};
use crate::{TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

/// `send!` for a camera route: a daemon that cannot be reached is named as a camera failure.
macro_rules! send_camera {
    ($client:expr, $operation:ident, $body:expr) => {{
        let body = $body;
        $client
            .call(|wire| {
                let body = &body;
                async move { wire.$operation(body).await }
            })
            .await
            .map_err(camera_failure)?
    }};
}

fn camera_failure(error: TrailClientError) -> TrailClientError {
    if error != unreachable_daemon() {
        return error;
    }
    TrailClientError::new(
        TrailClientErrorCode::DaemonUnavailable,
        "The Trail daemon could not be reached for the Camera operation.",
    )
    .retryable(true)
    .cause(TrailClientErrorCode::Internal)
}

impl TrailClient {
    fn model_client_kind(&self) -> TrailClientKind {
        TrailClientKind::from_raw(self.client_kind.as_str()).unwrap_or(TrailClientKind::Unknown)
    }

    pub(crate) fn camera_request(&self, device_id: &str) -> trail_api::CameraDeviceRequest {
        camera_device_request(device_id, self.model_client_kind(), &self.client_instance_id)
    }

    pub async fn describe_camera(&self, device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        let result: CameraDescriptionResult = mapped(send_camera!(self, describe_camera, request))?;
        validate_resolved_device_id(&result.device_id, "camera")?;
        Ok(result)
    }

    pub async fn set_camera_source(
        &self,
        device_id: &str,
        selection: &CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = selection.wire_request(device_id, self.model_client_kind(), &self.client_instance_id);
        // A video is prepared for the Emulator first, which takes about as long as it plays.
        let prepares = selection.source.kind == CameraSourceKind::Video;
        let result = self
            .call(|wire| {
                let wire = if prepares { wire.with_timeout(LONG_REQUEST_TIMEOUT) } else { wire };
                let request = &request;
                async move { wire.set_camera_source(request).await }
            })
            .await
            .map_err(camera_failure)?;
        camera_mutation(result)
    }

    pub async fn clear_camera(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        camera_mutation(send_camera!(self, clear_camera, request))
    }

    pub async fn camera_runtime_health(&self, device_id: &str) -> TrailClientResult<CameraRuntimeHealthResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        let result: CameraRuntimeHealthResult = mapped(send_camera!(self, get_camera_runtime_health, request))?;
        validate_resolved_device_id(&result.device_id, "camera")?;
        Ok(result)
    }

    pub async fn restart_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        camera_mutation(send_camera!(self, restart_camera_runtime, request))
    }

    pub async fn release_camera_runtime(&self, device_id: &str) -> TrailClientResult<CameraMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        camera_mutation(send_camera!(self, release_camera_runtime, request))
    }

    pub async fn confirm_camera_active(
        &self,
        device_id: &str,
    ) -> TrailClientResult<CameraActivationConfirmationResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        let result: CameraActivationConfirmationResult = mapped(send_camera!(self, confirm_camera_active, request))?;
        validate_resolved_device_id(&result.device_id, "camera")?;
        Ok(result)
    }

    pub async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        self.validate_operation_identity(device_id)?;
        let preview = CameraPreviewRequest::new(max_width, format).map_err(Refusal::into_client)?;
        let request = preview.wire_request(device_id, self.model_client_kind(), &self.client_instance_id);
        preview_of(send_camera!(self, capture_camera_preview, request))
    }

    pub async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<CameraCodesResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.camera_request(device_id);
        let result: CameraCodesResult = mapped(send_camera!(self, read_camera_codes, request))?;
        validate_resolved_device_id(&result.device_id, "camera")?;
        Ok(result)
    }
}

fn camera_mutation(answer: trail_api::CameraMutationResponse) -> TrailClientResult<CameraMutationResult> {
    let result: CameraMutationResult = mapped(answer)?;
    validate_resolved_device_id(&result.device_id, "camera")?;
    Ok(result)
}

/// The preview from the answer's headers and body; `204` is a device with no picture yet.
fn preview_of(answer: BinaryResponse) -> TrailClientResult<CameraPreviewResult> {
    let provenance = CameraPreviewProvenance {
        device_id: answer.header("X-Trail-Device-ID"),
        session_id: answer.header("X-Trail-Session-ID"),
        generation: answer.header("X-Trail-Session-Generation").and_then(|value| value.parse().ok()),
        correlation_id: answer.header("X-Trail-Correlation-ID"),
    };
    let frame = if answer.no_content { None } else { Some(preview_frame(answer)?) };
    CameraPreviewResult::from_response(provenance, TrailProtocolVersion::CURRENT, frame).map_err(Refusal::into_client)
}

fn preview_frame(answer: BinaryResponse) -> TrailClientResult<CameraPreviewFrame> {
    let invalid =
        |field: &str| protocol_mismatch("The daemon returned invalid Camera wire data.").detail("field", field);
    let format = match answer.header("Content-Type").as_deref() {
        Some("image/png") => CameraPreviewFormat::Png,
        Some("image/jpeg") => CameraPreviewFormat::Jpeg,
        _ => return Err(invalid("camera.preview.body")),
    };
    if answer.body.len() > CAMERA_PREVIEW_MAXIMUM_BYTES {
        return Err(invalid("camera.preview.body"));
    }
    let number = |name: &str| answer.header(name).and_then(|value| value.parse::<f64>().ok());
    let integer = |name: &str| answer.header(name).and_then(|value| value.parse::<i64>().ok());
    let origin = answer.header("X-Trail-Camera-Preview-Origin");
    let headers = CameraPreviewFrameHeaders {
        width: integer("X-Trail-Pixel-Width"),
        height: integer("X-Trail-Pixel-Height"),
        origin: origin.as_deref(),
        safe_area_x: number("X-Trail-Safe-Area-X"),
        safe_area_y: number("X-Trail-Safe-Area-Y"),
        safe_area_width: number("X-Trail-Safe-Area-Width"),
        safe_area_height: number("X-Trail-Safe-Area-Height"),
    };
    CameraPreviewFrame::from_response(format, answer.body, headers).map_err(Refusal::into_client)
}
