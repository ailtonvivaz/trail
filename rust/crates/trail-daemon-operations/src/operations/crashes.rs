//! Crashes collected on the devices.

use std::time::Duration;

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DeviceCatalog;
use trail_device::DeviceSelectionScope;

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

const DEFAULT_LIMIT: i64 = 50;

operations! {
    "listCrashes" => list,
    "readCrash" => read,
    "exportCrash" => export,
    "deleteCrashes" => delete,
}

async fn list(call: Call) -> OperationResult {
    let request: api::CrashListRequest = call.body()?;
    let since = request
        .since
        .as_deref()
        .map(|text| trail_diagnostics::dates::parse(text).ok_or(OperationFailure::RequestMismatch))
        .transpose()?;
    let device_id = crash_device(&call, request.device_id.as_deref()).await?;
    let filter = trail_wire::crash_filter(
        device_id,
        request.application_id,
        since,
        request.include_system,
        Some(request.limit.unwrap_or(DEFAULT_LIMIT)),
    );
    let crashes = call.application().list_crashes(&filter)?;
    OperationReply::json(&api::CrashListResponse {
        crashes: trail_wire::crash_summaries(&crashes),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn read(call: Call) -> OperationResult {
    let request: api::CrashReadRequest = call.body()?;
    let wait = request
        .wait_milliseconds
        .and_then(|milliseconds| u64::try_from(milliseconds).ok())
        .filter(|milliseconds| *milliseconds > 0)
        .map(Duration::from_millis);
    let (report, folder) = call.application().read_crash(&request.crash_id, wait).await?;
    OperationReply::json(&api::CrashReadResponse {
        summary: trail_wire::crash_summary(&report),
        report: (request.detail == Some(api::CrashDetail::Full)).then(|| trail_wire::crash_report(&report)),
        path: folder.to_string_lossy().into_owned(),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn export(call: Call) -> OperationResult {
    let request: api::CrashExportRequest = call.body()?;
    let export = call.application().export_crash(&request.crash_id, &request.directory)?;
    OperationReply::json(&api::CrashExportResponse {
        crash_id: export.crash_id,
        path: export.folder.to_string_lossy().into_owned(),
        files: export.files,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn delete(call: Call) -> OperationResult {
    let request: api::CrashDeleteRequest = call.body()?;
    if request.crash_ids.is_some() == request.filter.is_some() {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "A crash deletion takes exactly one of crashIds and filter.",
        )
        .into());
    }
    let filter = request.filter.as_ref();
    let device_id = crash_device(&call, filter.and_then(|filter| filter.device_id.as_deref())).await?;
    let filter = trail_wire::crash_filter(
        device_id,
        filter.and_then(|filter| filter.application_id.clone()),
        None,
        filter.and_then(|filter| filter.include_system),
        None,
    );
    let deleted = call.application().delete_crashes(request.crash_ids.as_deref(), &filter)?;
    OperationReply::json(&api::CrashDeleteResponse {
        deleted,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

/// The device a crash filter names. A canonical id stands for itself, listed or not: the crashes of
/// a device that is gone are still there.
async fn crash_device(call: &Call, selector: Option<&str>) -> TrailResult<Option<DeviceId>> {
    let Some(selector) = selector else { return Ok(None) };
    let named = DeviceCatalog::session_default(selector)?.unwrap_or(selector);
    if let Ok(device_id) = DeviceId::parse(named) {
        return Ok(Some(device_id));
    }
    let application = call.application();
    match application.resolve_device_selector(selector, DeviceSelectionScope::Started).await {
        Err(error) if matches!(error.code, TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceNotReady) => {
            application.resolve_device_selector(selector, DeviceSelectionScope::Discovered).await.map(Some)
        }
        resolved => resolved.map(Some),
    }
}
