//! Health, readiness, the device list and the life cycle of a device.

use trail_api as api;
use trail_wire::DeviceListContext;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getHealth" => health,
    "getHostReadiness" => host_readiness,
    "listDevices" => list,
    "startDevice" => start,
    "stopDevice" => stop,
    "restartDevice" => restart,
    "takeOverDevice" => take_over,
    "forgetDevice" => forget,
    "deleteDevice" => delete,
    "prepareDevice" => prepare,
    "useDevice" => use_device,
    "releaseDevice" => release,
    "getPhysicalDevicePreferences" => physical_device_preferences,
    "setPhysicalDevicePreferences" => set_physical_device_preferences,
    "presentDevice" => present,
}

async fn health(call: Call) -> OperationResult {
    let snapshot = call.application().health().await;
    // A daemon that no longer accepts work is not healthy, whatever its adapters say.
    call.application().require_admission()?;
    OperationReply::json(&trail_wire::health(&snapshot, call.correlation_id(), call.version()))
}

async fn host_readiness(call: Call) -> OperationResult {
    let report = call.application().host_readiness().await?;
    OperationReply::json(&trail_wire::host_readiness(&report, call.correlation_id(), call.version()))
}

async fn list(call: Call) -> OperationResult {
    let application = call.application();
    let snapshot = application.discover_devices().await?;
    let screen_readers = application.screen_reader_states().await?;
    let context = DeviceListContext {
        screen_readers: Some(&screen_readers),
        holders: Some(&application.device_holders(&snapshot)),
        stopping: Some(&application.stopping_device_ids()),
        usage: Some(&application.device_usage_projections()),
    };
    OperationReply::json(&trail_wire::device_list(&snapshot, &context, call.correlation_id(), call.version())?)
}

async fn start(call: Call) -> OperationResult {
    let request: api::DeviceStartRequest = call.body()?;
    // Life cycle selectors name a device in any state; Session operations keep the started-only
    // scope because they require readiness.
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let result = call.application().start_device(&device_id, request.cold_boot.unwrap_or(false)).await?;
    OperationReply::json(&trail_wire::device_start(&result, call.correlation_id(), call.version()))
}

async fn stop(call: Call) -> OperationResult {
    let request: api::DeviceStopRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let result = call.application().stop_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_stop(&result, call.correlation_id(), call.version()))
}

async fn restart(call: Call) -> OperationResult {
    let request: api::DeviceRestartRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let result = call.application().restart_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_restart(&result, call.correlation_id(), call.version()))
}

async fn take_over(call: Call) -> OperationResult {
    let request: api::DeviceTakeOverRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let previous = call.application().take_over_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_take_over(
        &device_id,
        previous.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}

async fn prepare(call: Call) -> OperationResult {
    let request: api::DevicePrepareRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    call.application().prepare_device(&device_id, request.confirm.unwrap_or(false)).await?;
    OperationReply::json(&trail_wire::device_prepare(&device_id, call.correlation_id(), call.version()))
}

async fn forget(call: Call) -> OperationResult {
    let request: api::DeviceForgetRequest = call.body()?;
    // The one operation that targets a device that is not connected.
    let device_id = call.application().resolve_known_device_selector(&request.device_id).await?;
    call.application().forget_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_forget(&device_id, call.correlation_id(), call.version()))
}

async fn delete(call: Call) -> OperationResult {
    let request: api::DeviceDeleteRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    call.application().delete_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_delete(&device_id, call.correlation_id(), call.version()))
}

async fn use_device(call: Call) -> OperationResult {
    let request: api::DeviceUseRequest = call.body()?;
    // A connected device only: a disconnected one answers `device_not_ready`.
    let device_id = call.device_in_any_state(&request.device_id).await?;
    let projection = call.application().use_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_use(&device_id, &projection, call.correlation_id(), call.version()))
}

async fn release(call: Call) -> OperationResult {
    let request: api::DeviceUseReleaseRequest = call.body()?;
    // A device that was unplugged while reconnecting must still be releasable.
    let device_id = call.application().resolve_known_device_selector(&request.device_id).await?;
    let released = call.application().release_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_use_release(&device_id, released, call.correlation_id(), call.version()))
}

async fn physical_device_preferences(call: Call) -> OperationResult {
    let preferences = call.application().physical_device_preferences().current().await;
    OperationReply::json(&trail_wire::physical_device_preferences(&preferences, call.correlation_id(), call.version()))
}

async fn set_physical_device_preferences(call: Call) -> OperationResult {
    let request: api::PhysicalDevicePreferencesChangeRequest = call.body()?;
    let preferences =
        call.application().physical_device_preferences().set(request.turn_on_wireless_when_plugged).await?;
    OperationReply::json(&trail_wire::physical_device_preferences(&preferences, call.correlation_id(), call.version()))
}

async fn present(call: Call) -> OperationResult {
    let request: api::DevicePresentationRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let receipt = call.application().present_device(&device_id).await?;
    OperationReply::json(&trail_wire::device_presentation(&receipt, call.correlation_id(), call.version()))
}
