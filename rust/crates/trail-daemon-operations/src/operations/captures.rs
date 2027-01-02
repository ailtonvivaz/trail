//! The Capture gallery.

use std::path::Path;

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{DaemonCaptureKind, DaemonCaptureReference, DaemonCaptureView, DaemonTimedCaptureView};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "startCapture" => start,
    "stopCapture" => stop,
    "appendCaptureViews" => append_views,
    "exportCapture" => export,
    "readCapture" => read,
    "importCapture" => import,
    "deleteCaptures" => delete,
    "listCaptures" => list,
}

async fn start(call: Call) -> OperationResult {
    let request: api::CaptureStartRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let (kind, operation) = match request.kind {
        api::CaptureKind::Image => (DaemonCaptureKind::Image, "capture.image"),
        api::CaptureKind::Video => (DaemonCaptureKind::Video, "capture.video"),
    };
    if request.full_page == Some(true) {
        if kind != DaemonCaptureKind::Image {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Only images can capture a full page.").into());
        }
        let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
        let owner = call.reader_owner(&reader, "screen.full-page")?;
        let scroll = trail_wire::full_page_request(&api::FullPageScreenshotRequest {
            device_id: request.device_id,
            client_kind: request.client_kind,
            client_instance_id: request.client_instance_id,
            application_id: request.application_id.clone(),
            within: None,
            max_pages: None,
            timeout_ms: None,
        })?;
        let status = call.application().capture_full_page(&device_id, request.application_id, &owner, scroll).await?;
        return capture(&call, &status);
    }
    let owner = call.owner(request.client_kind, &request.client_instance_id, operation)?;
    let status = call
        .application()
        .start_capture(&device_id, kind, request.application_id, request.device_sound, &owner)
        .await?;
    capture(&call, &status)
}

async fn stop(call: Call) -> OperationResult {
    let request: api::CaptureStopRequest = call.body()?;
    let status = call.application().stop_capture(&request.capture_id).await?;
    capture(&call, &status)
}

async fn append_views(call: Call) -> OperationResult {
    let request: api::CaptureViewsRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let views = request.views.iter().map(timed_view).collect::<TrailResult<Vec<_>>>()?;
    let accepted = call.application().append_capture_views(&device_id, &views)?;
    OperationReply::json(&api::CaptureViewsResponse {
        accepted: i64::try_from(accepted).unwrap_or(i64::MAX),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn export(call: Call) -> OperationResult {
    let request: api::CaptureExportRequest = call.body()?;
    let reference = trail_wire::capture_reference(request.capture_id.as_deref(), request.path.as_deref())?;
    let options = trail_wire::capture_export_options(&request)?;
    let export = call.application().export_capture(&reference, options, request.export_id.as_deref()).await?;
    OperationReply::json(&api::CaptureExportResponse {
        export: trail_wire::capture_export(&export)?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn read(call: Call) -> OperationResult {
    let request: api::CaptureReadRequest = call.body()?;
    let reference = trail_wire::capture_reference(request.capture_id.as_deref(), request.path.as_deref())?;
    let status = call.application().read_capture(&reference)?;
    capture(&call, &status)
}

async fn import(call: Call) -> OperationResult {
    let request: api::CaptureImportRequest = call.body()?;
    let DaemonCaptureReference::Path(path) = trail_wire::capture_reference(None, Some(&request.path))? else {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A Capture import needs a path.").into());
    };
    let (status, imported) = call.application().import_capture(Path::new(&path))?;
    OperationReply::json(&api::CaptureImportResponse {
        capture: trail_wire::capture(&status)?,
        imported,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn delete(call: Call) -> OperationResult {
    let request: api::CaptureDeleteRequest = call.body()?;
    let deleted = call.application().delete_captures(&request.capture_ids).await?;
    OperationReply::json(&api::CaptureDeleteResponse {
        deleted,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn list(call: Call) -> OperationResult {
    let request: api::CaptureListRequest = call.body()?;
    let device_id = match &request.device_id {
        Some(selector) => Some(match DeviceId::parse(selector) {
            // An app instance ends before its Captures do.
            Ok(id) if id.is_instance() => {
                id.check_access(call.through_remote())?;
                id
            }
            _ => call.device(selector).await?,
        }),
        None => None,
    };
    let kind = request.kind.map(|kind| match kind {
        api::CaptureKind::Image => DaemonCaptureKind::Image,
        api::CaptureKind::Video => DaemonCaptureKind::Video,
    });
    let captures = call.application().list_captures(device_id.as_ref(), kind)?;
    OperationReply::json(&api::CaptureListResponse {
        page_scans: Some(
            call.application()
                .page_scans(device_id.as_ref())
                .into_iter()
                .map(|(device_id, pages)| api::PageScan { device_id, pages: pages.into() })
                .collect(),
        ),
        captures: captures.iter().map(trail_wire::capture).collect::<TrailResult<_>>()?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

fn capture(call: &Call, status: &trail_daemon_services::DaemonCaptureStatus) -> OperationResult {
    OperationReply::json(&api::CaptureResponse {
        capture: trail_wire::capture(status)?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

fn timed_view(view: &api::CaptureView) -> TrailResult<DaemonTimedCaptureView> {
    let finite = view.rotation.iter().all(|value| value.is_finite())
        && view.hinge_angle_degrees.is_finite()
        && view.fold_turn_share.is_finite();
    if view.rotation.len() != 4 || !finite {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "A 3D view needs a finite angle, share and a 4-value rotation.",
        ));
    }
    let age = u64::try_from(view.age_milliseconds.unwrap_or(0)).unwrap_or(0);
    Ok(DaemonTimedCaptureView {
        age_nanoseconds: age.saturating_mul(1_000_000),
        view: DaemonCaptureView {
            hinge_angle_degrees: view.hinge_angle_degrees,
            rotation: view.rotation.clone(),
            fold_turn_share: view.fold_turn_share,
        },
    })
}
