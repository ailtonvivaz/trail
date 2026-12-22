//! How a device is held: its fold, its turn, its rotation lock, and a screen it protects.

use trail_api as api;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getDeviceFold" => fold,
    "changeDeviceFold" => change_fold,
    "changeDeviceOrientation" => change_orientation,
    "getDeviceRotationLock" => rotation_lock,
    "setDeviceRotationLock" => set_rotation_lock,
    "getProtectedScreen" => protected_screen,
}

async fn fold(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "device.fold.read")
        .await?;
    let observation = call.application().get_device_fold(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::device_fold(&observation, call.correlation_id(), call.version())?)
}

async fn change_fold(call: Call) -> OperationResult {
    let request: api::DeviceFoldChangeRequest = call.body()?;
    let change = trail_wire::device_fold_change_request(&request)?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "device.fold.change")
        .await?;
    let receipt = call.application().change_device_fold(&device_id, &owner, change).await?;
    OperationReply::json(&trail_wire::device_fold_change(&receipt, call.correlation_id(), call.version())?)
}

async fn change_orientation(call: Call) -> OperationResult {
    let request: api::DeviceOrientationChangeRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "device.orientation.change",
        )
        .await?;
    let orientation = trail_wire::held_orientation(request.orientation)?;
    let change = call.application().change_device_orientation(&device_id, &owner, orientation).await?;
    OperationReply::json(&trail_wire::device_orientation_change(&change, call.correlation_id(), call.version())?)
}

async fn rotation_lock(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "device.rotation-lock.read",
        )
        .await?;
    let observation = call.application().get_device_rotation_lock(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::device_rotation_lock(&observation, call.correlation_id(), call.version())?)
}

async fn set_rotation_lock(call: Call) -> OperationResult {
    let request: api::DeviceRotationLockChangeRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "device.rotation-lock.set",
        )
        .await?;
    let observation = call.application().set_device_rotation_lock(&device_id, &owner, request.automatic).await?;
    OperationReply::json(&trail_wire::device_rotation_lock(&observation, call.correlation_id(), call.version())?)
}

async fn protected_screen(call: Call) -> OperationResult {
    let request: api::OutputRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "device.protected-screen.read",
        )
        .await?;
    let observation = call.application().get_protected_screen(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::protected_screen_response(&observation, call.correlation_id(), call.version())?)
}
