//! Routing a device's traffic through the Network proxy.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::{ResponseMetadata, TrailClientError, TrailClientErrorCode};
use crate::{invalid_output, is_canonical_identifier, wire_metadata};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkProxyConfiguration {
    pub host: String,
    pub port: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ca_certificate_path: Option<String>,
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

impl NetworkProxyConfiguration {
    /// The host of a proxy on this computer.
    pub const LOCAL_HOST: &'static str = "127.0.0.1";

    pub fn new(
        host: impl Into<String>,
        port: i64,
        ca_certificate_path: Option<String>,
        traffic_id: impl Into<String>,
        application_id: impl Into<String>,
    ) -> Result<Self, TrailClientError> {
        let (host, traffic_id, application_id) =
            (host.into(), traffic_id.into(), application_id.into());
        if !is_canonical_identifier(&host)
            || !(1..=65_535).contains(&port)
            || !is_canonical_identifier(&traffic_id)
            || !is_canonical_identifier(&application_id)
        {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Invalid Network configuration.",
            ));
        }
        Ok(Self {
            host,
            port,
            ca_certificate_path,
            traffic_id,
            application_id,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkProxyConfigurationResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub proxy: String,
    pub mechanism: String,
    pub ca_installed: bool,
    pub requires_relaunch: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkProxyClearResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub cleared: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkProxyProbeResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub verified: bool,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none")]
    pub traffic_id: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub metadata: ResponseMetadata,
}

// --- Wire ---

/// The Session generation of an answer about one device, when its identity holds.
fn session_generation(device_id: &str, session_id: &str, generation: i64) -> Option<u64> {
    let generation = u64::try_from(generation).ok().filter(|value| *value > 0)?;
    (is_canonical_identifier(device_id) && !session_id.is_empty()).then_some(generation)
}

impl TryFrom<api::NetworkProxyConfigurationResponse> for NetworkProxyConfigurationResult {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkProxyConfigurationResponse) -> Result<Self, TrailClientError> {
        let generation =
            session_generation(&source.device_id, &source.session_id, source.generation)
                .filter(|_| !source.proxy.is_empty() && !source.mechanism.is_empty())
                .ok_or_else(|| invalid_output("network.configuration"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            proxy: source.proxy,
            mechanism: source.mechanism,
            ca_installed: source.ca_installed,
            requires_relaunch: source.requires_relaunch,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::NetworkProxyClearResponse> for NetworkProxyClearResult {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkProxyClearResponse) -> Result<Self, TrailClientError> {
        let generation =
            session_generation(&source.device_id, &source.session_id, source.generation)
                .filter(|_| source.cleared)
                .ok_or_else(|| invalid_output("network.clear"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            cleared: source.cleared,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::NetworkProxyProbeResponse> for NetworkProxyProbeResult {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkProxyProbeResponse) -> Result<Self, TrailClientError> {
        let consistent = source.process_id.is_none_or(|value| value > 0)
            && source
                .traffic_id
                .as_deref()
                .is_none_or(is_canonical_identifier)
            && source.reason.as_ref().is_none_or(|value| !value.is_empty())
            && source.verified == source.reason.is_none();
        let generation =
            session_generation(&source.device_id, &source.session_id, source.generation)
                .filter(|_| consistent)
                .ok_or_else(|| invalid_output("network.probe"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            verified: source.verified,
            traffic_id: source.traffic_id,
            process_id: source.process_id,
            reason: source.reason,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn wire<T: serde::de::DeserializeOwned>(extra: serde_json::Value) -> T {
        let mut value = json!({
            "deviceId": "ios-simulator:fixture", "sessionId": "session", "generation": 3,
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        });
        let object = value.as_object_mut().unwrap();
        object.extend(extra.as_object().unwrap().clone());
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn a_configuration_is_checked_before_it_is_sent() {
        let new = |port, traffic: &str| {
            NetworkProxyConfiguration::new("127.0.0.1", port, None, traffic, "com.example.app")
        };
        assert!(new(8_888, "capture").is_ok());
        assert!(new(0, "capture").is_err());
        assert!(new(65_536, "capture").is_err());
        assert!(new(1, "capture ").is_err());
    }

    #[test]
    fn configure_clear_and_probe_keep_their_identity() {
        let configured = NetworkProxyConfigurationResult::try_from(wire::<
            api::NetworkProxyConfigurationResponse,
        >(json!({
            "proxy": "127.0.0.1:8888", "mechanism": "system",
            "caInstalled": true, "requiresRelaunch": false
        })))
        .unwrap();
        assert_eq!(configured.generation, 3);

        let kept = NetworkProxyClearResult::try_from(wire::<api::NetworkProxyClearResponse>(
            json!({"cleared": false}),
        ));
        assert_eq!(kept.unwrap_err().detail("field"), Some("network.clear"));

        let probe = |extra| {
            NetworkProxyProbeResult::try_from(wire::<api::NetworkProxyProbeResponse>(extra))
        };
        let verified = probe(json!({"verified": true, "processId": 7})).unwrap();
        assert!(!serde_json::to_string(&verified).unwrap().contains("reason"));
        assert!(probe(json!({"verified": false})).is_err());
        assert!(probe(json!({"verified": true, "reason": "none"})).is_err());
    }
}
