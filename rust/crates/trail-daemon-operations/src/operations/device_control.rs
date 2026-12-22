//! Who drives a device, and taking it back.

use trail_api as api;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getDeviceDrivers" => drivers,
    "getDeviceControl" => holder,
    "releaseDeviceControl" => release,
}

async fn drivers(call: Call) -> OperationResult {
    let request: api::DeviceDriversRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let snapshot = call.application().device_drivers().snapshot(&device_id);
    OperationReply::json(&trail_wire::device_drivers(&snapshot.drivers, snapshot.controller.as_ref(), &device_id))
}

async fn holder(call: Call) -> OperationResult {
    let request: api::DeviceControlRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let controller = call.application().device_control_holder(&device_id)?;
    OperationReply::json(&trail_wire::device_control(
        &device_id,
        controller.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}

async fn release(call: Call) -> OperationResult {
    let request: api::DeviceControlReleaseRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let previous = call.application().release_device_control(&device_id).await?;
    OperationReply::json(&trail_wire::device_control_release(
        &device_id,
        previous.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}
