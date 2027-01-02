//! Camera injection: previews, codes, sources, runtime and transactions, and the host's cameras.

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    CameraActivationConfirmationResult, CameraCapabilityDescription, CameraCodesResult, CameraDescriptionResult,
    CameraMutationResult, CameraPreviewResult, CameraRuntimeHealthResult, CameraRuntimeSnapshot, CameraSource,
    CameraTransactionReport, HostCameraAuthorizationState, HostCameraCatalog, HostCameraKind,
};

use crate::core::{ResponseHeaders, diagnostic, exact_int, header_text, metadata};

/// A closed domain value as the contract's, matched by its wire text.
fn by_text<T: serde::de::DeserializeOwned>(text: &str) -> TrailResult<T> {
    serde_json::from_value(text.into()).map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "A camera value is not in the wire contract.").detail("value", text)
    })
}

fn generation(value: u64) -> TrailResult<i64> {
    i64::try_from(value)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "Camera generation does not fit the wire integer."))
}

fn preview_common(
    source: &CameraPreviewResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<ResponseHeaders> {
    Ok(vec![
        ("X-Trail-Protocol-Version", version.to_string()),
        ("Cache-Control", "no-store".to_owned()),
        ("X-Trail-Correlation-ID", header_text(correlation_id)),
        ("X-Trail-Device-ID", header_text(source.device_id.as_str())),
        ("X-Trail-Session-ID", header_text(&source.session_id)),
        ("X-Trail-Session-Generation", generation(source.generation)?.to_string()),
    ])
}

pub fn camera_preview_headers(
    source: &CameraPreviewResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<ResponseHeaders> {
    let Some(frame) = &source.frame else {
        return Err(TrailError::new(TrailErrorCode::Internal, "Camera preview frame is absent."));
    };
    // A header holding a number keeps its fraction (`390.0`).
    let number = |value: i64| format!("{:?}", value as f64);
    let mut headers = preview_common(source, correlation_id, version)?;
    headers.extend([
        ("X-Trail-Camera-Preview-Origin", frame.origin.as_str().to_owned()),
        ("X-Trail-Pixel-Width", frame.width.to_string()),
        ("X-Trail-Pixel-Height", frame.height.to_string()),
        ("X-Trail-Safe-Area-X", number(frame.safe_area.x)),
        ("X-Trail-Safe-Area-Y", number(frame.safe_area.y)),
        ("X-Trail-Safe-Area-Width", number(frame.safe_area.width)),
        ("X-Trail-Safe-Area-Height", number(frame.safe_area.height)),
    ]);
    Ok(headers)
}

pub fn camera_preview_no_content_headers(
    source: &CameraPreviewResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<ResponseHeaders> {
    preview_common(source, correlation_id, version)
}

pub fn camera_codes(
    source: &CameraCodesResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraCodeReadResponse> {
    Ok(api::CameraCodeReadResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: generation(source.generation)?,
        codes: source
            .codes
            .as_ref()
            .map(|codes| {
                codes
                    .iter()
                    .map(|code| {
                        TrailResult::Ok(api::CameraFrameCode {
                            payload: code.payload.clone(),
                            symbology: by_text(code.symbology.as_str())?,
                        })
                    })
                    .collect::<TrailResult<_>>()
            })
            .transpose()?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn camera_description(
    source: &CameraDescriptionResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraDescriptionResponse> {
    Ok(api::CameraDescriptionResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: generation(source.generation)?,
        description: capability_description(&source.description)?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn camera_mutation(
    source: &CameraMutationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraMutationResponse> {
    Ok(api::CameraMutationResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: generation(source.generation)?,
        report: transaction_report(&source.report)?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn camera_runtime_health(
    source: &CameraRuntimeHealthResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraRuntimeHealthResponse> {
    camera_state(
        &source.device_id,
        &source.session_id,
        source.generation,
        source.healthy,
        &source.runtime,
        correlation_id,
        version,
    )
}

/// The `camera` observation topic's value: the Camera health route's payload, from the state the
/// Camera controller published.
pub fn camera_state(
    device_id: &DeviceId,
    session_id: &str,
    session_generation: u64,
    healthy: bool,
    runtime: &CameraRuntimeSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraRuntimeHealthResponse> {
    Ok(api::CameraRuntimeHealthResponse {
        device_id: device_id.as_str().to_owned(),
        session_id: session_id.to_owned(),
        generation: generation(session_generation)?,
        healthy,
        runtime: runtime_snapshot(runtime)?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn camera_activation_confirmation(
    source: &CameraActivationConfirmationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::CameraActivationConfirmationResponse> {
    Ok(api::CameraActivationConfirmationResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: generation(source.generation)?,
        confirmed: source.confirmed,
        runtime: runtime_snapshot(&source.runtime)?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn camera_source(source: &CameraSource) -> TrailResult<api::CameraSource> {
    Ok(api::CameraSource {
        kind: by_text(source.kind.as_str())?,
        path: source.path.clone(),
        webcam_id: source.webcam_id.clone(),
        fit: by_text(source.fit.as_str())?,
        mirror: Some(source.mirror),
    })
}

fn capability_description(source: &CameraCapabilityDescription) -> TrailResult<api::CameraDescription> {
    let kinds = |kinds: &[trail_tools::CameraSourceKind]| {
        kinds.iter().map(|kind| by_text(kind.as_str())).collect::<TrailResult<Vec<_>>>()
    };
    Ok(api::CameraDescription {
        supported_sources: kinds(&source.supported_sources)?,
        requires_cold_boot: kinds(&source.requires_cold_boot)?,
        fit_sources: Some(kinds(&source.fit_sources)?),
        mirror_sources: Some(kinds(&source.mirror_sources)?),
        cold_boot_policy: by_text(source.cold_boot_policy.as_str())?,
        cold_boot_hint: source.cold_boot_hint.clone(),
        applies_on: by_text(source.applies_on.as_str())?,
        surfaces: source
            .surfaces
            .iter()
            .map(|surface| api::CameraSurfaceCoverage {
                id: surface.id.clone(),
                supported: surface.supported,
                note: surface.note.clone(),
            })
            .collect(),
        preview_origin: source.preview_origin.map(|origin| by_text(origin.as_str())).transpose()?,
        frame: source
            .frame
            .as_ref()
            .map(|frame| {
                TrailResult::Ok(api::CameraFrameGeometry {
                    width: frame.width,
                    height: frame.height,
                    safe_area: frame.safe_area.as_ref().map(|area| api::CameraFrameRect {
                        x: area.x,
                        y: area.y,
                        width: area.width,
                        height: area.height,
                    }),
                    source: by_text(frame.source.as_str())?,
                })
            })
            .transpose()?,
        runtime: runtime_snapshot(&source.runtime)?,
        warnings: source.warnings.iter().map(diagnostic).collect(),
    })
}

fn runtime_snapshot(source: &CameraRuntimeSnapshot) -> TrailResult<api::CameraRuntimeSnapshot> {
    Ok(api::CameraRuntimeSnapshot {
        has_qr_code: source.has_qr_code,
        state: by_text(source.state.as_str())?,
        capture_state: source.capture_state.map(|state| by_text(state.as_str())).transpose()?,
        active_source: source.active_source.as_ref().map(camera_source).transpose()?,
        pending_source: source.pending_source.as_ref().map(camera_source).transpose()?,
        application_id: source.application_id.clone(),
        process_id: source.process_id,
        diagnostic: source.diagnostic.as_ref().map(diagnostic),
    })
}

fn transaction_report(source: &CameraTransactionReport) -> TrailResult<api::CameraTransactionReport> {
    Ok(api::CameraTransactionReport {
        operation: by_text(source.operation.as_str())?,
        disposition: by_text(source.disposition.as_str())?,
        previous: runtime_snapshot(&source.previous)?,
        current: runtime_snapshot(&source.current)?,
        failure: source.failure.as_ref().map(diagnostic),
        rollback_failure: source.rollback_failure.as_ref().map(diagnostic),
    })
}

fn host_camera_authorization(source: HostCameraAuthorizationState) -> api::HostCameraAuthorizationState {
    match source {
        HostCameraAuthorizationState::Authorized => api::HostCameraAuthorizationState::Authorized,
        HostCameraAuthorizationState::Denied => api::HostCameraAuthorizationState::Denied,
        HostCameraAuthorizationState::Restricted => api::HostCameraAuthorizationState::Restricted,
        HostCameraAuthorizationState::NotDetermined => api::HostCameraAuthorizationState::NotDetermined,
        HostCameraAuthorizationState::NotApplicable => api::HostCameraAuthorizationState::NotApplicable,
    }
}

fn host_camera_kind(source: HostCameraKind) -> api::HostCameraKind {
    match source {
        HostCameraKind::BuiltIn => api::HostCameraKind::BuiltIn,
        HostCameraKind::External => api::HostCameraKind::External,
        HostCameraKind::Continuity => api::HostCameraKind::Continuity,
        HostCameraKind::DeskView => api::HostCameraKind::DeskView,
        HostCameraKind::Virtual => api::HostCameraKind::Virtual,
        HostCameraKind::Unknown => api::HostCameraKind::Unknown,
    }
}

pub fn host_camera_catalog(
    device_id: &DeviceId,
    session_id: &str,
    session_generation: u64,
    catalog: &HostCameraCatalog,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::HostCameraCatalogResponse> {
    Ok(api::HostCameraCatalogResponse {
        device_id: device_id.as_str().to_owned(),
        session_id: session_id.to_owned(),
        generation: exact_int(session_generation, "generation")?,
        catalog: api::HostCameraCatalog {
            authorization: host_camera_authorization(catalog.authorization),
            devices: catalog
                .devices
                .iter()
                .map(|device| {
                    TrailResult::Ok(api::HostCameraDevice {
                        id: device.id.clone(),
                        name: device.name.clone(),
                        kind: host_camera_kind(device.kind),
                        supported: device.supported,
                        selected: device.selected,
                        is_default: device.is_default,
                        diagnostics: device.diagnostics.iter().map(diagnostic).collect(),
                    })
                })
                .collect::<TrailResult<_>>()?,
            diagnostics: catalog.diagnostics.iter().map(diagnostic).collect(),
        },
        metadata: metadata(correlation_id, version),
    })
}
