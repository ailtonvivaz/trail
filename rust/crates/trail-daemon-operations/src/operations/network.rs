//! The network of an app: the proxy a device sends its traffic through, the React Native app behind
//! it, the captured traffic and the condition it is shaped with.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};
use trail_network::{
    NetworkBodyReference, NetworkCondition, NetworkConditionProfile, NetworkEvent, NetworkFlowFilter,
    NetworkProxyConfiguration, NetworkProxyProbeRequest, NetworkTrafficStartRequest,
};
use trail_wire::{NetworkFlowQuery, RetainedNetworkEvents, header_text};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "configureNetworkProxy" => configure_proxy,
    "clearNetworkProxy" => clear_proxy,
    "probeNetworkProxy" => probe_proxy,
    "getReactNativeStatus" => react_native_status,
    "reconnectReactNative" => reconnect_react_native,
    "startNetworkTraffic" => start_traffic,
    "getNetworkTrafficState" => traffic_state,
    "stopNetworkTraffic" => stop_traffic,
    "readNetworkBody" => read_body,
    "exportNetworkHAR" => export_har,
    "readNetworkEventBackfill" => event_backfill,
    "applyNetworkCondition" => apply_condition,
    "getNetworkConditionState" => condition_state,
    "clearNetworkCondition" => clear_condition,
    "reconcileNetworkCondition" => reconcile_condition,
    "queryNetworkFlows" => query_flows,
}

const DEFAULT_FLOW_LIMIT: i64 = 20;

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

async fn start_traffic(call: Call) -> OperationResult {
    let request: api::NetworkTrafficStartRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let mut start = NetworkTrafficStartRequest::new(request.application_id.as_str(), request.traffic_id.clone())?;
    start.javascript_only = request.javascript_only.unwrap_or_default();
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.network.capture")?;
    let state = call.application().start_network_traffic(&device_id, start, &owner).await?;
    OperationReply::json(&trail_wire::network_traffic_state(&state, call.correlation_id(), call.version())?)
}

async fn traffic_state(call: Call) -> OperationResult {
    let request: api::NetworkTrafficDeviceRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let state = call.application().network_traffic_state(&device_id).await?;
    OperationReply::json(&trail_wire::network_traffic_state(&state, call.correlation_id(), call.version())?)
}

async fn stop_traffic(call: Call) -> OperationResult {
    let request: api::NetworkTrafficDeviceRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let state = call.application().stop_network_traffic(&device_id).await?;
    OperationReply::json(&trail_wire::network_traffic_state(&state, call.correlation_id(), call.version())?)
}

async fn read_body(call: Call) -> OperationResult {
    let request: api::NetworkBodyReadRequest = call.body()?;
    let source = request.reference;
    let reference = NetworkBodyReference::new(
        source.sha256,
        source.byte_count,
        source.captured_count,
        source.media_type,
        source.charset,
        source.content_encoding,
        source.filename,
        source.truncated,
    )?;
    let sha256 = reference.sha256.clone();
    let data = call.application().read_network_body(&request.traffic_id, reference).await?;
    let headers = vec![
        ("X-Trail-Protocol-Version", call.version().to_string()),
        ("X-Trail-Traffic-ID", header_text(&request.traffic_id)),
        ("X-Trail-Body-SHA256", sha256),
        ("X-Trail-Body-Byte-Count", data.len().to_string()),
        ("Content-Length", data.len().to_string()),
    ];
    Ok(OperationReply::bytes("application/octet-stream", headers, data))
}

async fn export_har(call: Call) -> OperationResult {
    let request: api::NetworkTrafficArtifactRequest = call.body()?;
    let data = call.application().export_network_har(&request.traffic_id).await?;
    let har = String::from_utf8(data)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The generated Network HAR was not valid UTF-8."))?;
    let mut reply = OperationReply::json(&har)?;
    reply.headers.push(("X-Trail-Traffic-ID", header_text(&request.traffic_id)));
    Ok(reply)
}

async fn event_backfill(call: Call) -> OperationResult {
    let request: api::NetworkEventBackfillRequest = call.body()?;
    let events = call.application().read_network_event_backfill(&request.traffic_id, request.limit).await?;
    OperationReply::json(&trail_wire::network_event_backfill(
        &request.traffic_id,
        &events,
        call.correlation_id(),
        call.version(),
    )?)
}

async fn apply_condition(call: Call) -> OperationResult {
    let request: api::NetworkConditionApplyRequest = call.body()?;
    let condition = network_condition(&request.condition)?;
    let state = call.application().apply_network_condition(&request.traffic_id, condition).await?;
    OperationReply::json(&trail_wire::network_condition_state(&state, call.correlation_id(), call.version())?)
}

async fn condition_state(call: Call) -> OperationResult {
    let request: api::NetworkTrafficArtifactRequest = call.body()?;
    let state = call.application().network_condition_state(&request.traffic_id).await?;
    OperationReply::json(&trail_wire::network_condition_state(&state, call.correlation_id(), call.version())?)
}

async fn clear_condition(call: Call) -> OperationResult {
    let request: api::NetworkTrafficArtifactRequest = call.body()?;
    let state = call.application().clear_network_condition(&request.traffic_id).await?;
    OperationReply::json(&trail_wire::network_condition_state(&state, call.correlation_id(), call.version())?)
}

async fn reconcile_condition(call: Call) -> OperationResult {
    let request: api::NetworkTrafficArtifactRequest = call.body()?;
    let state = call.application().reconcile_network_condition(&request.traffic_id).await?;
    OperationReply::json(&trail_wire::network_condition_state(&state, call.correlation_id(), call.version())?)
}

fn network_condition(source: &api::NetworkCondition) -> Result<NetworkCondition, TrailError> {
    let profile = match source.profile {
        api::NetworkConditionProfile::Unlimited => NetworkConditionProfile::Unlimited,
        api::NetworkConditionProfile::Wifi => NetworkConditionProfile::Wifi,
        api::NetworkConditionProfile::V4g => NetworkConditionProfile::FourG,
        api::NetworkConditionProfile::V3g => NetworkConditionProfile::ThreeG,
        api::NetworkConditionProfile::Edge => NetworkConditionProfile::Edge,
        api::NetworkConditionProfile::Offline => NetworkConditionProfile::Offline,
        api::NetworkConditionProfile::Custom => NetworkConditionProfile::Custom,
    };
    NetworkCondition::new(profile, source.down_kbps, source.up_kbps, source.latency_ms, source.loss, source.offline)
}

async fn query_flows(call: Call) -> OperationResult {
    let request: api::NetworkFlowQueryRequest = call.body()?;
    let filter = NetworkFlowFilter::new(
        request.host.clone(),
        request.method.clone(),
        request.status.as_deref(),
        request.route.clone(),
    )?;
    let broker = call.application().network_event_broker();
    // The traffic id names its device when the request does not.
    let device_id = match &request.device_id {
        Some(selector) => call.device(selector).await?,
        None => broker.device_id_owning_traffic(&request.traffic_id)?,
    };
    let limit = request.limit.unwrap_or(DEFAULT_FLOW_LIMIT);
    let is_list = request.operation == api::NetworkFlowQueryOperation::List;
    if !(1..=100).contains(&limit) || is_list != request.flow_id.is_none() || !(is_list || filter.is_empty()) {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Network flow query arguments do not match the selected operation.",
        )
        .into());
    }
    let retained = broker.retained(&device_id, &request.traffic_id)?;
    let matches = |events: &[&NetworkEvent]| filter.matches(events);
    let query = NetworkFlowQuery {
        operation: request.operation,
        flow_id: request.flow_id.as_deref(),
        limit: limit.unsigned_abs() as usize,
        matches: (!filter.is_empty()).then_some(&matches),
    };
    OperationReply::json(&trail_wire::network_flow_query_response(
        &device_id,
        &request.traffic_id,
        &query,
        RetainedNetworkEvents {
            events: &retained.events,
            dropped_count: retained.dropped_count,
            active: retained.active,
        },
        call.correlation_id(),
        call.version(),
    )?)
}
