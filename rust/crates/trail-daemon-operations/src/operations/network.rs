//! The proxy a device sends its traffic through, and the React Native app behind it.

use trail_api as api;
use trail_network::{NetworkProxyConfiguration, NetworkProxyProbeRequest};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "configureNetworkProxy" => configure_proxy,
    "clearNetworkProxy" => clear_proxy,
    "probeNetworkProxy" => probe_proxy,
    "getReactNativeStatus" => react_native_status,
    "reconnectReactNative" => reconnect_react_native,
}

async fn configure_proxy(call: Call) -> OperationResult {
    let request: api::NetworkProxyConfigurationRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let configuration = NetworkProxyConfiguration::new(
        request.host.as_str(),
        request.port,
        request.ca_certificate_path.clone(),
        request.traffic_id.as_str(),
        request.application_id.as_str(),
    )?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.network.configure")?;
    let result = call.application().configure_network_proxy(&device_id, &configuration, &owner).await?;
    OperationReply::json(&trail_wire::network_configuration(&result, call.correlation_id(), call.version())?)
}

async fn clear_proxy(call: Call) -> OperationResult {
    let request: api::NetworkProxyClearRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.network.clear")
        .await?;
    let result = call.application().clear_network_proxy(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::network_clear(&result, call.correlation_id(), call.version())?)
}

async fn probe_proxy(call: Call) -> OperationResult {
    let request: api::NetworkProxyProbeRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let probe = NetworkProxyProbeRequest::new(request.traffic_id.as_str(), request.application_id.as_str())?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.network.probe")?;
    let result = call.application().probe_network_proxy(&device_id, &probe, &owner).await?;
    OperationReply::json(&trail_wire::network_probe(&result, call.correlation_id(), call.version())?)
}

async fn react_native_status(call: Call) -> OperationResult {
    let request: api::ReactNativeStatusRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.reactNative.status",
        )
        .await?;
    let status = call.application().react_native_status(&device_id, &request.application_id, &owner).await?;
    OperationReply::json(&trail_wire::react_native_status(
        &status,
        &device_id,
        &request.application_id,
        call.correlation_id(),
        call.version(),
    ))
}

async fn reconnect_react_native(call: Call) -> OperationResult {
    let request: api::ReactNativeStatusRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.reactNative.reconnect",
        )
        .await?;
    let status = call.application().reconnect_react_native(&device_id, &request.application_id, &owner).await?;
    OperationReply::json(&trail_wire::react_native_status(
        &status,
        &device_id,
        &request.application_id,
        call.correlation_id(),
        call.version(),
    ))
}
