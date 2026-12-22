//! Network traffic: proxy configuration and probe, the traffic's state, events, bodies and
//! conditions.

use trail_api as api;
use trail_base::TrailResult;
use trail_network::{
    NetworkBodyReference, NetworkBodySummary, NetworkCondition, NetworkConditionProfile,
    NetworkConditionState, NetworkEvent, NetworkEventKind, NetworkFailureKind,
    NetworkFailureStage, NetworkProxyClearResult, NetworkProxyConfigurationResult,
    NetworkProxyProbeResult, NetworkTiming, NetworkTimingPhaseKind, NetworkTrafficInspector,
    NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficState,
};

use crate::core::{exact_int, exact_int64, metadata};

same_names!(fn lifecycle(NetworkTrafficLifecycle) -> api::NetworkTrafficStateResponseLifecycle {
    Off, Starting, Intercepting, ReattachRequired, Stopping, Failed,
});
same_names!(pub fn network_traffic_source(NetworkTrafficSource) -> api::NetworkTrafficSource {
    Proxy, Javascript,
});
same_names!(pub(crate) fn event_kind(NetworkEventKind) -> api::NetworkEventKind {
    Request, Response, Timing, Error,
});
same_names!(pub(crate) fn failure_stage(NetworkFailureStage) -> api::NetworkFailureStage {
    Request, Response, Connect, Tls, Proxy, Unknown,
});
same_names!(pub(crate) fn failure_kind(NetworkFailureKind) -> api::NetworkFailureKind {
    Dns, Connection, Tls, Timeout, Cancelled, Proxy, Unknown,
});
same_names!(fn timing_phase(NetworkTimingPhaseKind) -> api::NetworkTimingPhaseKind {
    Upload, Wait, Download,
});

pub fn network_configuration(
    source: &NetworkProxyConfigurationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkProxyConfigurationResponse> {
    Ok(api::NetworkProxyConfigurationResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        proxy: source.proxy.clone(),
        mechanism: source.mechanism.clone(),
        ca_installed: source.ca_installed,
        requires_relaunch: source.requires_relaunch,
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_clear(
    source: &NetworkProxyClearResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkProxyClearResponse> {
    Ok(api::NetworkProxyClearResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        cleared: source.cleared,
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_probe(
    source: &NetworkProxyProbeResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkProxyProbeResponse> {
    Ok(api::NetworkProxyProbeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        verified: source.verified,
        traffic_id: source.traffic_id.clone(),
        process_id: source.process_id,
        reason: source.reason.clone(),
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_traffic_state(
    source: &NetworkTrafficState,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkTrafficStateResponse> {
    Ok(api::NetworkTrafficStateResponse {
        device_id: source.device_id.as_str().to_owned(),
        lifecycle: lifecycle(source.lifecycle),
        traffic_id: source.traffic_id.clone(),
        application_id: source.application_id.clone(),
        session_id: source.session_id.clone(),
        generation: source
            .generation
            .map(|generation| exact_int(generation, "generation"))
            .transpose()?,
        proxy: source.proxy.clone(),
        mechanism: source.mechanism.clone(),
        ca_installed: source.ca_installed,
        requires_relaunch: source.requires_relaunch,
        verified: source.verified,
        open_connection_count: source.open_connection_count,
        reason: source.reason.clone(),
        source: source.source.map(network_traffic_source),
        inspector: source.inspector.as_ref().map(network_traffic_inspector),
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_traffic_inspector(
    source: &NetworkTrafficInspector,
) -> api::NetworkTrafficInspector {
    api::NetworkTrafficInspector {
        endpoint: source.endpoint.clone(),
        target_id: source.target_id.clone(),
        react_native_version: source.react_native_version.clone(),
    }
}

pub fn network_event_backfill(
    traffic_id: &str,
    events: &[NetworkEvent],
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkEventBackfillResponse> {
    Ok(api::NetworkEventBackfillResponse {
        traffic_id: traffic_id.to_owned(),
        events: events.iter().map(network_event).collect::<TrailResult<_>>()?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_condition_state(
    source: &NetworkConditionState,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkConditionStateResponse> {
    Ok(api::NetworkConditionStateResponse {
        traffic_id: source.traffic_id.clone(),
        condition: network_condition(&source.condition),
        generation: exact_int64(source.generation, "networkCondition.generation")?,
        metadata: metadata(correlation_id, version),
    })
}

pub fn network_body_reference(source: &NetworkBodyReference) -> api::NetworkBodyReference {
    api::NetworkBodyReference {
        sha256: source.sha256.clone(),
        byte_count: source.byte_count,
        captured_count: source.captured_count,
        media_type: source.media_type.clone(),
        charset: source.charset.clone(),
        content_encoding: source.content_encoding.clone(),
        filename: source.filename.clone(),
        truncated: source.truncated,
    }
}

fn network_event(source: &NetworkEvent) -> TrailResult<api::NetworkEvent> {
    Ok(api::NetworkEvent {
        kind: event_kind(source.kind),
        flow_id: source.flow_id.clone(),
        observed_at: source.observed_at.clone(),
        monotonic_nanoseconds: source
            .monotonic_nanoseconds
            .map(|value| exact_int64(value, "networkEvent.monotonicNanoseconds"))
            .transpose()?,
        method: source.method.clone(),
        url: source.url.clone(),
        status: source.status,
        status_text: source.status_text.clone(),
        headers: source.headers.as_ref().map(|headers| {
            headers
                .iter()
                .map(|(name, value)| (name.clone(), value.clone()))
                .collect()
        }),
        body: source.body.as_ref().map(network_body_summary),
        timing: source.timing.as_ref().map(network_timing),
        failure_stage: source.failure_stage.map(failure_stage),
        failure_kind: source.failure_kind.map(failure_kind),
        error_code: source.error_code.clone(),
        error_message: source.error_message.clone(),
    })
}

fn network_body_summary(source: &NetworkBodySummary) -> api::NetworkBodySummary {
    api::NetworkBodySummary {
        byte_count: source.byte_count,
        captured_byte_count: source.captured_byte_count,
        truncated: source.truncated,
        content_type: source.content_type.clone(),
        reference: source.reference.as_ref().map(network_body_reference),
    }
}

pub(crate) fn network_timing(source: &NetworkTiming) -> api::NetworkTiming {
    api::NetworkTiming {
        total_milliseconds: source.total_milliseconds,
        phases: source
            .phases
            .iter()
            .map(|phase| api::NetworkTimingPhase {
                kind: timing_phase(phase.kind),
                start_milliseconds: phase.start_milliseconds,
                duration_milliseconds: phase.duration_milliseconds,
            })
            .collect(),
    }
}

fn network_condition(source: &NetworkCondition) -> api::NetworkCondition {
    use NetworkConditionProfile as Profile;
    let profile = match source.profile {
        Profile::Unlimited => api::NetworkConditionProfile::Unlimited,
        Profile::Wifi => api::NetworkConditionProfile::Wifi,
        Profile::FourG => api::NetworkConditionProfile::V4g,
        Profile::ThreeG => api::NetworkConditionProfile::V3g,
        Profile::Edge => api::NetworkConditionProfile::Edge,
        Profile::Offline => api::NetworkConditionProfile::Offline,
        Profile::Custom => api::NetworkConditionProfile::Custom,
    };
    api::NetworkCondition {
        profile,
        down_kbps: source.down_kbps,
        up_kbps: source.up_kbps,
        latency_ms: source.latency_milliseconds,
        loss: source.loss,
        offline: source.offline,
    }
}
