//! What Trail can read of a React Native app through Metro.

use serde::{Deserialize, Serialize};

use crate::{ResponseMetadata, TrailClientError};
use crate::{invalid_output, is_canonical_identifier, wire_metadata};

crate::wire_enum! {
    /// The single source chosen by the daemon for this app.
    NetworkTrafficSource {
        Proxy => "proxy",
        Javascript => "javascript",
        Debug => "debug",
        Instance => "instance",
    }
}

/// The React Native inspector a `javascript` traffic reads from.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NetworkTrafficInspector {
    /// Metro endpoint, e.g. `127.0.0.1:8081`.
    pub endpoint: String,
    #[serde(rename = "targetId")]
    pub target_id: String,
    #[serde(rename = "reactNativeVersion", skip_serializing_if = "Option::is_none")]
    pub react_native_version: Option<String>,
}

crate::wire_enum! {
    ReactNativeInspectionState {
        /// A Metro answers and lists this app's target on this device.
        Connected => "connected",
        /// No Metro answered.
        NoMetro => "noMetro",
        /// Metro answers without a target for this app here (release build, other app, not running).
        TargetNotFound => "targetNotFound",
        /// More than one device matches; Trail does not guess.
        AmbiguousTarget => "ambiguousTarget",
        /// Another debugger (React Native DevTools) took the app, which allows one at a time. Trail
        /// waits for a reconnect request.
        Displaced => "displaced",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReactNativeTargetCapabilities {
    #[serde(rename = "supportsMultipleDebuggers")]
    pub supports_multiple_debuggers: bool,
    #[serde(rename = "nativePageReloads")]
    pub native_page_reloads: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReactNativeStatusTarget {
    pub id: String,
    #[serde(rename = "deviceName", skip_serializing_if = "Option::is_none")]
    pub device_name: Option<String>,
    pub capabilities: ReactNativeTargetCapabilities,
    #[serde(rename = "reactNativeVersion", skip_serializing_if = "Option::is_none")]
    pub react_native_version: Option<String>,
}

/// Whether Trail can read the app's JavaScript through Metro, and why not when it cannot.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReactNativeStatus {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub state: ReactNativeInspectionState,
    /// Metro endpoint that answered, e.g. `127.0.0.1:8081`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub metro: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<ReactNativeStatusTarget>,
    pub metadata: ResponseMetadata,
}

// Reading the wire.

impl From<trail_api::NetworkTrafficSource> for NetworkTrafficSource {
    fn from(source: trail_api::NetworkTrafficSource) -> Self {
        match source {
            trail_api::NetworkTrafficSource::Proxy => Self::Proxy,
            trail_api::NetworkTrafficSource::Javascript => Self::Javascript,
            trail_api::NetworkTrafficSource::Debug => Self::Debug,
            trail_api::NetworkTrafficSource::Instance => Self::Instance,
        }
    }
}

impl From<trail_api::NetworkTrafficInspector> for NetworkTrafficInspector {
    fn from(source: trail_api::NetworkTrafficInspector) -> Self {
        Self {
            endpoint: source.endpoint,
            target_id: source.target_id,
            react_native_version: source.react_native_version,
        }
    }
}

impl TryFrom<trail_api::ReactNativeStatusResponse> for ReactNativeStatus {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ReactNativeStatusResponse) -> Result<Self, TrailClientError> {
        use trail_api::ReactNativeStatusResponseState as Wire;
        if !is_canonical_identifier(&source.device_id) {
            return Err(invalid_output("reactNative.status"));
        }
        let state = match source.state {
            Wire::Connected => ReactNativeInspectionState::Connected,
            Wire::NoMetro => ReactNativeInspectionState::NoMetro,
            Wire::TargetNotFound => ReactNativeInspectionState::TargetNotFound,
            Wire::AmbiguousTarget => ReactNativeInspectionState::AmbiguousTarget,
            Wire::Displaced => ReactNativeInspectionState::Displaced,
        };
        Ok(Self {
            device_id: source.device_id,
            application_id: source.application_id,
            state,
            metro: source.metro,
            target: source.target.map(|target| ReactNativeStatusTarget {
                id: target.id,
                device_name: target.device_name,
                capabilities: ReactNativeTargetCapabilities {
                    supports_multiple_debuggers: target.capabilities.supports_multiple_debuggers,
                    native_page_reloads: target.capabilities.native_page_reloads,
                },
                react_native_version: target.react_native_version,
            }),
            metadata: wire_metadata(source.metadata),
        })
    }
}
