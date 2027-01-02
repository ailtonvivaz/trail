//! The state of a device's traffic capture, as every client reads it.

use serde::{Deserialize, Deserializer, Serialize};
use trail_base::{DeviceId, TrailResult};

use crate::tools::network_models::NetworkProxyConfiguration;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NetworkTrafficLifecycle {
    #[serde(rename = "off")]
    Off,
    #[serde(rename = "starting")]
    Starting,
    #[serde(rename = "intercepting")]
    Intercepting,
    #[serde(rename = "reattach-required")]
    ReattachRequired,
    #[serde(rename = "stopping")]
    Stopping,
    #[serde(rename = "failed")]
    Failed,
}

impl NetworkTrafficLifecycle {
    pub const ALL: [Self; 6] =
        [Self::Off, Self::Starting, Self::Intercepting, Self::ReattachRequired, Self::Stopping, Self::Failed];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Starting => "starting",
            Self::Intercepting => "intercepting",
            Self::ReattachRequired => "reattach-required",
            Self::Stopping => "stopping",
            Self::Failed => "failed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct NetworkTrafficStartRequest {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none")]
    pub traffic_id: Option<String>,
    #[serde(rename = "javascriptOnly", skip_serializing_if = "std::ops::Not::not")]
    pub javascript_only: bool,
}

impl NetworkTrafficStartRequest {
    pub fn new(application_id: impl Into<String>, traffic_id: Option<String>) -> TrailResult<Self> {
        let validated = NetworkProxyConfiguration::on_loopback(
            1,
            None,
            traffic_id.clone().unwrap_or_else(|| "generated-traffic".to_owned()),
            application_id,
        )?;
        Ok(Self {
            application_id: validated.application_id,
            traffic_id: traffic_id.map(|_| validated.traffic_id),
            javascript_only: false,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkTrafficStartRequest {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "applicationId")]
            application_id: String,
            #[serde(rename = "trafficId")]
            traffic_id: Option<String>,
            #[serde(default, rename = "javascriptOnly")]
            javascript_only: bool,
        }
        let raw = Raw::deserialize(deserializer)?;
        let mut request =
            Self::new(raw.application_id, raw.traffic_id).map_err(|error| serde::de::Error::custom(error.message))?;
        request.javascript_only = raw.javascript_only;
        Ok(request)
    }
}

/// The single source chosen by the daemon for this app.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NetworkTrafficSource {
    #[serde(rename = "proxy")]
    Proxy,
    #[serde(rename = "javascript")]
    Javascript,
    #[serde(rename = "debug")]
    Debug,
    #[serde(rename = "instance")]
    Instance,
}

impl NetworkTrafficSource {
    pub const ALL: [Self; 4] = [Self::Proxy, Self::Javascript, Self::Debug, Self::Instance];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Proxy => "proxy",
            Self::Javascript => "javascript",
            Self::Debug => "debug",
            Self::Instance => "instance",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// The React Native inspector a `javascript` traffic reads from.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkTrafficInspector {
    /// Metro endpoint, e.g. `127.0.0.1:8081`.
    pub endpoint: String,
    #[serde(rename = "targetId")]
    pub target_id: String,
    #[serde(rename = "reactNativeVersion", skip_serializing_if = "Option::is_none", default)]
    pub react_native_version: Option<String>,
}

impl NetworkTrafficInspector {
    pub fn new(
        endpoint: impl Into<String>,
        target_id: impl Into<String>,
        react_native_version: Option<String>,
    ) -> Self {
        Self { endpoint: endpoint.into(), target_id: target_id.into(), react_native_version }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkTrafficState {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    pub lifecycle: NetworkTrafficLifecycle,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none", default)]
    pub traffic_id: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none", default)]
    pub application_id: Option<String>,
    #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none", default)]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub generation: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub proxy: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub mechanism: Option<String>,
    #[serde(rename = "caInstalled", skip_serializing_if = "Option::is_none", default)]
    pub ca_installed: Option<bool>,
    #[serde(rename = "requiresRelaunch", skip_serializing_if = "Option::is_none", default)]
    pub requires_relaunch: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub verified: Option<bool>,
    #[serde(rename = "openConnectionCount")]
    pub open_connection_count: i64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub reason: Option<String>,
    /// `None` reads as the proxy.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub source: Option<NetworkTrafficSource>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub inspector: Option<NetworkTrafficInspector>,
}

impl NetworkTrafficState {
    /// A state with nothing but the device and its lifecycle; the rest is filled in by field.
    pub fn new(device_id: DeviceId, lifecycle: NetworkTrafficLifecycle) -> Self {
        Self {
            device_id,
            lifecycle,
            traffic_id: None,
            application_id: None,
            session_id: None,
            generation: None,
            proxy: None,
            mechanism: None,
            ca_installed: None,
            requires_relaunch: None,
            verified: None,
            open_connection_count: 0,
            reason: None,
            source: None,
            inspector: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::DeviceNamespace;

    #[test]
    fn a_start_request_validates_and_keeps_an_absent_traffic_id_absent() {
        let request = NetworkTrafficStartRequest::new("com.example.app", None).unwrap();
        assert_eq!(request.traffic_id, None);
        assert_eq!(serde_json::to_string(&request).unwrap(), r#"{"applicationId":"com.example.app"}"#);
        assert!(NetworkTrafficStartRequest::new("com.example._app", None).is_err());
        assert!(
            serde_json::from_str::<NetworkTrafficStartRequest>(r#"{"applicationId":"x","trafficId":" t"}"#).is_err()
        );
    }

    #[test]
    fn state_keys_match_the_wire_and_omit_what_is_absent() {
        let device = DeviceId::new(DeviceNamespace::IosSimulator, "STATE").unwrap();
        let mut state = NetworkTrafficState::new(device, NetworkTrafficLifecycle::ReattachRequired);
        state.traffic_id = Some("t".into());
        state.source = Some(NetworkTrafficSource::Javascript);
        let json = serde_json::to_value(&state).unwrap();
        assert_eq!(json["lifecycle"], "reattach-required");
        assert_eq!(json["trafficId"], "t");
        assert_eq!(json["source"], "javascript");
        assert_eq!(json["openConnectionCount"], 0);
        assert!(json.get("proxy").is_none());
        assert_eq!(serde_json::from_value::<NetworkTrafficState>(json).unwrap(), state);
    }
}
