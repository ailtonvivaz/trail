//! What a device's tools can do, its logs and performance, and an app's permissions.

use trail_api as api;
use trail_diagnostics::{LogArchiveExportRequest, LogBackfillRequest, PerformanceSampleRequest};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listToolCapabilities" => capabilities,
    "readLogBackfill" => log_backfill,
    "exportLogArchive" => export_log_archive,
    "samplePerformance" => sample_performance,
    "listAppPermissions" => list_permissions,
    "setAppPermission" => set_permission,
    "resetAppPermissions" => reset_permissions,
}

async fn capabilities(call: Call) -> OperationResult {
    let request: api::ToolCapabilitiesRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.capabilities")
        .await?;
    let report = call.application().tool_capabilities(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::tool_capabilities(&report, call.correlation_id(), call.version())?)
}

async fn log_backfill(call: Call) -> OperationResult {
    let request: api::LogBackfillRequest = call.body()?;
    let backfill = LogBackfillRequest::new(
        trail_wire::log_backfill_scope(request.scope),
        request.application_id.clone(),
        request.limit,
        request.lookback_seconds,
        request.source.map(trail_wire::log_source),
    )?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.logs.backfill")
        .await?;
    let result = call.application().read_log_backfill(&device_id, &backfill, &owner).await?;
    OperationReply::json(&trail_wire::log_backfill(&result, call.correlation_id(), call.version())?)
}

async fn export_log_archive(call: Call) -> OperationResult {
    let request: api::LogArchiveExportRequest = call.body()?;
    let export = LogArchiveExportRequest::new(request.lookback_seconds, request.destination_directory.as_str())?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.logs.archive-export",
        )
        .await?;
    let result = call.application().export_log_archive(&device_id, &export, &owner).await?;
    OperationReply::json(&api::LogArchiveExportResponse {
        path: result.path,
        bytes: result.bytes,
        duration_ms: result.duration_milliseconds,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn sample_performance(call: Call) -> OperationResult {
    let request: api::PerformanceSampleRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let sample = PerformanceSampleRequest::new(request.application_id.clone(), request.process_id)?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.performance.sample")?;
    let result = call.application().sample_performance(&device_id, &sample, &owner).await?;
    OperationReply::json(&trail_wire::performance_sample(&result, call.correlation_id(), call.version())?)
}

async fn list_permissions(call: Call) -> OperationResult {
    let request: api::AppPermissionsRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.permissions.list",
        )
        .await?;
    let result = call.application().list_app_permissions(&device_id, &request.bundle_id, &owner).await?;
    OperationReply::json(&trail_wire::app_permissions(&result, call.correlation_id(), call.version())?)
}

async fn set_permission(call: Call) -> OperationResult {
    let request: api::SetAppPermissionRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.permissions.set")
        .await?;
    let mutation = call
        .application()
        .set_app_permission(
            &device_id,
            &request.bundle_id,
            trail_wire::permission_kind(request.kind),
            trail_wire::permission_status(request.status),
            &owner,
        )
        .await?;
    OperationReply::json(&trail_wire::app_permissions(&mutation.permissions, call.correlation_id(), call.version())?)
}

async fn reset_permissions(call: Call) -> OperationResult {
    let request: api::AppPermissionsRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.permissions.reset",
        )
        .await?;
    let mutation = call.application().reset_app_permissions(&device_id, &request.bundle_id, &owner).await?;
    OperationReply::json(&trail_wire::app_permissions(&mutation.permissions, call.correlation_id(), call.version())?)
}
