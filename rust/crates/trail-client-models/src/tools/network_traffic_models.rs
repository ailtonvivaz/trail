//! The state of a device's Network traffic capture.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::{NetworkTrafficInspector, NetworkTrafficSource, ResponseMetadata, TrailClientError};
use crate::{invalid_output, invalid_wire_integer, is_canonical_identifier, wire_metadata};

crate::wire_enum! {
    NetworkTrafficLifecycle {
        Off => "off",
        Starting => "starting",
        Intercepting => "intercepting",
        ReattachRequired => "reattach-required",
        Stopping => "stopping",
        Failed => "failed",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkTrafficState {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub lifecycle: NetworkTrafficLifecycle,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none")]
    pub traffic_id: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub generation: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mechanism: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ca_installed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requires_relaunch: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verified: Option<bool>,
    pub open_connection_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Absent reads as the proxy.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<NetworkTrafficSource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inspector: Option<NetworkTrafficInspector>,
    pub metadata: ResponseMetadata,
}

// --- Wire ---

impl TryFrom<api::NetworkTrafficStateResponse> for NetworkTrafficState {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkTrafficStateResponse) -> Result<Self, TrailClientError> {
        let not_empty = |value: &Option<String>| value.as_ref().is_none_or(|v| !v.is_empty());
        let lifecycle = NetworkTrafficLifecycle::from_raw(source.lifecycle.as_str()).filter(|_| {
            is_canonical_identifier(&source.device_id)
                && source
                    .traffic_id
                    .as_deref()
                    .is_none_or(is_canonical_identifier)
                && source
                    .application_id
                    .as_deref()
                    .is_none_or(is_canonical_identifier)
                && not_empty(&source.session_id)
                && source.generation.is_none_or(|value| value > 0)
                && not_empty(&source.proxy)
                && not_empty(&source.mechanism)
                && source.open_connection_count >= 0
                && not_empty(&source.reason)
        });
        let Some(lifecycle) = lifecycle else {
            return Err(invalid_output("network.captureState"));
        };
        let generation = source
            .generation
            .map(|value| {
                u64::try_from(value)
                    .map_err(|_| invalid_wire_integer("network.captureState.generation"))
            })
            .transpose()?;
        Ok(Self {
            device_id: source.device_id,
            lifecycle,
            traffic_id: source.traffic_id,
            application_id: source.application_id,
            session_id: source.session_id,
            generation,
            proxy: source.proxy,
            mechanism: source.mechanism,
            ca_installed: source.ca_installed,
            requires_relaunch: source.requires_relaunch,
            verified: source.verified,
            open_connection_count: source.open_connection_count,
            reason: source.reason,
            source: source
                .source
                .and_then(|value| NetworkTrafficSource::from_raw(value.as_str())),
            inspector: source.inspector.map(|inspector| NetworkTrafficInspector {
                endpoint: inspector.endpoint,
                target_id: inspector.target_id,
                react_native_version: inspector.react_native_version,
            }),
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_traffic_state_is_read_from_the_wire() {
        let wire: api::NetworkTrafficStateResponse = serde_json::from_value(json!({
            "deviceId": "ios-simulator:fixture", "lifecycle": "reattach-required",
            "trafficId": "capture", "applicationId": "com.example.app", "generation": 3,
            "openConnectionCount": 0,
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let state = NetworkTrafficState::try_from(wire.clone()).unwrap();
        assert_eq!(state.lifecycle, NetworkTrafficLifecycle::ReattachRequired);
        assert_eq!(state.generation, Some(3));
        assert_eq!(
            serde_json::to_string(&state).unwrap(),
            r#"{"deviceId":"ios-simulator:fixture","lifecycle":"reattach-required","trafficId":"capture","applicationId":"com.example.app","generation":3,"openConnectionCount":0,"metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#
        );

        let mut broken = wire;
        broken.open_connection_count = -1;
        let error = NetworkTrafficState::try_from(broken).unwrap_err();
        assert_eq!(error.detail("field"), Some("network.captureState"));
    }
}
