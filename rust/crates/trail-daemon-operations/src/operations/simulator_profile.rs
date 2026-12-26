//! How Trail runs iOS Simulators: the profile, its catalog, its changes and what a device weighs.

use trail_api as api;
use trail_api::SimulatorProfileChangeOperation as Change;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SimulatorHomeLayoutChange;
use trail_wire::DaemonSimulatorProfileReport;

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

operations! {
    "getSimulatorProfileCatalog" => catalog,
    "getSimulatorProfile" => read,
    "changeSimulatorProfile" => change,
    "measureSimulatorProfile" => measure,
}

async fn catalog(call: Call) -> OperationResult {
    let summary = call.application().simulator_profile().catalog().await?;
    OperationReply::json(&trail_wire::simulator_profile_catalog(&summary, call.correlation_id(), call.version()))
}

async fn read(call: Call) -> OperationResult {
    let request: api::SimulatorProfileReadRequest = call.body()?;
    let device_id = optional_device(&call, request.device_id.as_deref()).await?;
    let profile = call.application().simulator_profile();
    let report = profile.report_with_application(device_id.as_ref(), request.bundle_id.as_deref()).await?;
    reply(&call, &report)
}

async fn change(call: Call) -> OperationResult {
    let request: api::SimulatorProfileChangeRequest = call.body()?;
    let report = changed(&call, request).await.map_err(OperationFailure::from)?;
    reply(&call, &report)
}

async fn changed(
    call: &Call,
    request: api::SimulatorProfileChangeRequest,
) -> TrailResult<DaemonSimulatorProfileReport> {
    let profile = call.application().simulator_profile();
    let operation = request.operation;
    if operation == Change::SetSlim {
        let enabled = request.slim_enabled.ok_or_else(|| {
            TrailError::new(TrailErrorCode::InvalidArgument, "Turning slimming on or off needs slimEnabled.")
        })?;
        let device_id = optional_device(call, request.device_id.as_deref()).await?;
        return profile.set_slim(enabled, device_id.as_ref()).await;
    }
    let feature = match operation {
        Change::EnableFeature | Change::DisableFeature => {
            Some(trail_wire::require_feature(request.feature.as_deref(), operation)?)
        }
        _ => None,
    };
    let selector = trail_wire::require_device_selector(request.device_id.as_deref(), operation)?;
    let device_id = call.device_in_any_state(&selector).await?;
    let reason = request.reason.as_deref().unwrap_or("user");
    if let Some(feature) = feature {
        return profile.set_feature(feature, operation == Change::EnableFeature, reason, &device_id).await;
    }
    match operation {
        Change::SlimNow => profile.slim_now(&device_id).await,
        Change::RestoreStock => profile.restore_stock(&device_id).await,
        Change::ClearAppleWidgets => {
            profile.request_home_layout_change(SimulatorHomeLayoutChange::ClearAppleWidgets, &device_id).await
        }
        Change::RestoreHomeLayout => {
            profile.request_home_layout_change(SimulatorHomeLayoutChange::Restore, &device_id).await
        }
        Change::CancelHomeLayoutChange => profile.cancel_home_layout_change(&device_id).await,
        Change::EnableAll | Change::DisableAll => {
            profile.set_all(operation == Change::EnableAll, reason, &device_id).await
        }
        // The others returned above.
        Change::ResetDevice | Change::SetSlim | Change::EnableFeature | Change::DisableFeature => {
            profile.reset_device(&device_id).await
        }
    }
}

async fn measure(call: Call) -> OperationResult {
    let request: api::SimulatorProfileMeasurementRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    // A negative count asks for no process, as zero does.
    let top_count = request.top_count.and_then(|count| usize::try_from(count).ok()).unwrap_or(0);
    let measurement = call.application().simulator_profile().measure(&device_id, top_count).await?;
    OperationReply::json(&trail_wire::simulator_profile_measurement(
        &measurement,
        &device_id,
        call.correlation_id(),
        call.version(),
    ))
}

async fn optional_device(call: &Call, selector: Option<&str>) -> TrailResult<Option<DeviceId>> {
    match selector {
        Some(selector) if !selector.is_empty() => call.device_in_any_state(selector).await.map(Some),
        _ => Ok(None),
    }
}

fn reply(call: &Call, report: &DaemonSimulatorProfileReport) -> OperationResult {
    OperationReply::json(&trail_wire::simulator_profile(report, call.correlation_id(), call.version()))
}
