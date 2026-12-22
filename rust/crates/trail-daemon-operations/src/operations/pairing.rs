//! Pairing a physical device over Wi‑Fi, its wireless connections and the adb server.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "startPhysicalDevicePairing" => start,
    "getPhysicalDevicePairing" => read,
    "cancelPhysicalDevicePairing" => cancel,
    "connectPhysicalDevice" => connect,
    "disconnectPhysicalDevice" => disconnect,
    "useDeviceOverWifi" => use_over_wifi,
    "restartADBServer" => restart_adb_server,
}

async fn start(call: Call) -> OperationResult {
    let request: api::PhysicalDevicePairingRequest = call.body()?;
    let request = trail_wire::physical_device_pairing_request(&request);
    let ticket = call.application().start_physical_device_pairing(request).await?;
    OperationReply::json(&trail_wire::physical_device_pairing_ticket(&ticket, call.correlation_id(), call.version()))
}

async fn read(call: Call) -> OperationResult {
    let request: api::PhysicalDevicePairingReference = call.body()?;
    let ticket = call.application().physical_device_pairing_ticket(&request.id).await?;
    OperationReply::json(&trail_wire::physical_device_pairing_ticket(&ticket, call.correlation_id(), call.version()))
}

async fn cancel(call: Call) -> OperationResult {
    let request: api::PhysicalDevicePairingReference = call.body()?;
    let pairing = call.application().cancel_physical_device_pairing(&request.id).await?;
    OperationReply::json(&trail_wire::physical_device_pairing_response(&pairing, call.correlation_id(), call.version()))
}

async fn connect(call: Call) -> OperationResult {
    let request: api::PhysicalDeviceConnectionRequest = call.body()?;
    let platform = trail_wire::device_platform(request.platform);
    let device_id = call.application().connect_physical_device(platform, &request.address).await?;
    OperationReply::json(&trail_wire::physical_device_connection_response(
        device_id.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}

/// What a disconnection request asks to drop.
#[derive(Debug, PartialEq, Eq)]
enum DisconnectionTarget<'a> {
    Address(&'a str),
    Device(&'a str),
}

/// Exactly one of `address` or `deviceId`; anything else is `invalid_argument` naming the field.
fn disconnection_target(request: &api::PhysicalDeviceDisconnectionRequest) -> TrailResult<DisconnectionTarget<'_>> {
    match (request.address.as_deref(), request.device_id.as_deref()) {
        (Some(address), None) => Ok(DisconnectionTarget::Address(address)),
        (None, Some(selector)) => Ok(DisconnectionTarget::Device(selector)),
        (address, _) => {
            Err(TrailError::new(TrailErrorCode::InvalidArgument, "Give exactly one of address or deviceId.")
                .detail("field", if address.is_none() { "deviceId" } else { "address" }))
        }
    }
}

async fn disconnect(call: Call) -> OperationResult {
    let request: api::PhysicalDeviceDisconnectionRequest = call.body()?;
    let device_id = match disconnection_target(&request)? {
        DisconnectionTarget::Address(address) => {
            let platform = trail_wire::device_platform(request.platform);
            call.application().disconnect_physical_device(platform, address).await?;
            None
        }
        DisconnectionTarget::Device(selector) => {
            let device_id = call.device_in_any_state(selector).await?;
            call.application().disconnect_device_wireless(&device_id).await?;
            Some(device_id)
        }
    };
    OperationReply::json(&trail_wire::physical_device_connection_response(
        device_id.as_ref(),
        call.correlation_id(),
        call.version(),
    ))
}

async fn use_over_wifi(call: Call) -> OperationResult {
    let request: api::DeviceWifiConnectionRequest = call.body()?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    call.application().use_device_over_wifi(&device_id).await?;
    OperationReply::json(&trail_wire::physical_device_connection_response(
        Some(&device_id),
        call.correlation_id(),
        call.version(),
    ))
}

async fn restart_adb_server(call: Call) -> OperationResult {
    call.application().restart_adb_server().await?;
    Ok(OperationReply::no_content())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(address: Option<&str>, device_id: Option<&str>) -> api::PhysicalDeviceDisconnectionRequest {
        api::PhysicalDeviceDisconnectionRequest {
            platform: api::DevicePlatform::Android,
            address: address.map(str::to_owned),
            device_id: device_id.map(str::to_owned),
        }
    }

    #[test]
    fn a_disconnection_names_exactly_one_target() {
        let by_address = request(Some("192.0.2.4:5555"), None);
        assert_eq!(disconnection_target(&by_address), Ok(DisconnectionTarget::Address("192.0.2.4:5555")));
        let by_device = request(None, Some("Pixel"));
        assert_eq!(disconnection_target(&by_device), Ok(DisconnectionTarget::Device("Pixel")));

        for (refused, field) in
            [(request(None, None), "deviceId"), (request(Some("192.0.2.4:5555"), Some("Pixel")), "address")]
        {
            let error = disconnection_target(&refused).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            assert_eq!(error.message, "Give exactly one of address or deviceId.");
            assert_eq!(error.detail_value("field"), Some(field));
        }
    }
}
