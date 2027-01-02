use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, DevicePlatform};

use super::{ResponseMetadata, TrailClientError, invalid_output, wire_metadata};

/// Preferences apply only to the new copy, never to the selected device.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TrailInstanceOptions {
    pub loopback_port: Option<i64>,
    pub device_sound: Option<bool>,
    pub metro: bool,
    pub foldable: bool,
    /// `None` leaves the choice to the daemon.
    pub offline: Option<bool>,
}

crate::wire_enum! {
    TrailInstanceState {
        Ready => "ready",
        Discarding => "discarding",
        CleanupRequired => "cleanupRequired",
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailInstanceStatusBar {
    pub time: String,
    pub style: String,
    pub tablet: bool,
    pub height: i64,
    pub screen_width: i64,
    pub screen_height: i64,
}

/// The public handle never carries an engine credential, process ID or host file path.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailInstance {
    pub device_id: String,
    pub platform: DevicePlatform,
    pub application_id: String,
    pub engine: String,
    pub version: String,
    pub state: TrailInstanceState,
    pub offline: bool,
    pub operations: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub loopback_port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_sound: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_bar: Option<TrailInstanceStatusBar>,
}

impl TrailInstance {
    pub fn summary(&self) -> String {
        format!(
            "{}  {}  {} {}  {}  {}",
            self.device_id,
            self.application_id,
            self.engine,
            self.version,
            self.state.as_str(),
            if self.offline { "offline" } else { "online" }
        )
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct TrailInstanceResult {
    pub instance: TrailInstance,
    pub metadata: ResponseMetadata,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct TrailInstanceList {
    pub instances: Vec<TrailInstance>,
    pub metadata: ResponseMetadata,
}

impl TrailInstanceList {
    pub fn summary(&self) -> String {
        if self.instances.is_empty() {
            return "No app instances.".into();
        }
        self.instances.iter().map(TrailInstance::summary).collect::<Vec<_>>().join("\n")
    }
}

impl TryFrom<trail_api::AppInstance> for TrailInstance {
    type Error = TrailClientError;
    fn try_from(value: trail_api::AppInstance) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("instance.deviceId");
        let id = DeviceId::parse(&value.device_id).map_err(|_| invalid())?;
        let platform = id.namespace().platform();
        if !id.is_instance() || platform.as_str() != value.platform.as_str() {
            return Err(invalid());
        }
        if value.operations.iter().any(|op| op == "get_react_native")
            && (platform != DevicePlatform::Ios || value.loopback_port.is_none())
        {
            return Err(invalid_output("instance.metro"));
        }
        let folds = value.operations.iter().any(|op| op == "get_fold");
        if folds != value.operations.iter().any(|op| op == "set_fold") || (folds && platform != DevicePlatform::Android)
        {
            return Err(invalid_output("instance.foldable"));
        }
        if value.application_id.is_empty() || value.engine.is_empty() || value.version.is_empty() {
            return Err(invalid_output("instance"));
        }
        Ok(Self {
            device_id: value.device_id,
            platform,
            application_id: value.application_id,
            engine: value.engine,
            version: value.version,
            state: match value.state {
                trail_api::AppInstanceState::Ready => TrailInstanceState::Ready,
                trail_api::AppInstanceState::Discarding => TrailInstanceState::Discarding,
                trail_api::AppInstanceState::CleanupRequired => TrailInstanceState::CleanupRequired,
            },
            offline: value.offline,
            operations: value.operations,
            status_bar: value.status_bar.map(|bar| TrailInstanceStatusBar {
                time: bar.time,
                style: bar.style,
                tablet: bar.tablet,
                height: bar.height,
                screen_width: bar.screen_width,
                screen_height: bar.screen_height,
            }),
            device_sound: value.device_sound,
            loopback_port: value
                .loopback_port
                .map(|port| {
                    if !(1..=65535).contains(&port) {
                        return Err(invalid_output("instance.loopbackPort"));
                    }
                    Ok(port as u16)
                })
                .transpose()?,
        })
    }
}

impl TryFrom<trail_api::AppInstanceResponse> for TrailInstanceResult {
    type Error = TrailClientError;
    fn try_from(value: trail_api::AppInstanceResponse) -> Result<Self, Self::Error> {
        Ok(Self { instance: value.instance.try_into()?, metadata: wire_metadata(value.metadata) })
    }
}

impl TryFrom<trail_api::AppInstancesResponse> for TrailInstanceList {
    type Error = TrailClientError;
    fn try_from(value: trail_api::AppInstancesResponse) -> Result<Self, Self::Error> {
        let instances = value.instances.into_iter().map(TrailInstance::try_from).collect::<Result<Vec<_>, _>>()?;
        let mut ids = std::collections::HashSet::new();
        if !instances.iter().all(|item| ids.insert(&item.device_id)) {
            return Err(invalid_output("instances.deviceId"));
        }
        Ok(Self { instances, metadata: wire_metadata(value.metadata) })
    }
}
