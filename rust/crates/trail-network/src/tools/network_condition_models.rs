//! Network conditions the traffic proxy imposes: bandwidth, latency, loss, offline.

use serde::{Deserialize, Deserializer, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::support::text::{contains_control, is_trimmed};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NetworkConditionProfile {
    #[serde(rename = "unlimited")]
    Unlimited,
    #[serde(rename = "wifi")]
    Wifi,
    #[serde(rename = "4g")]
    FourG,
    #[serde(rename = "3g")]
    ThreeG,
    #[serde(rename = "edge")]
    Edge,
    #[serde(rename = "offline")]
    Offline,
    #[serde(rename = "custom")]
    Custom,
}

impl NetworkConditionProfile {
    pub const ALL: [Self; 7] =
        [Self::Unlimited, Self::Wifi, Self::FourG, Self::ThreeG, Self::Edge, Self::Offline, Self::Custom];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Unlimited => "unlimited",
            Self::Wifi => "wifi",
            Self::FourG => "4g",
            Self::ThreeG => "3g",
            Self::Edge => "edge",
            Self::Offline => "offline",
            Self::Custom => "custom",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

struct CanonicalValues {
    down_kbps: i64,
    up_kbps: i64,
    latency_milliseconds: i64,
    loss: f64,
    offline: bool,
}

/// The effective condition applied by the traffic proxy. Built-in profiles are canonical:
/// callers cannot attach arbitrary numbers to a built-in name and misreport what was applied.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkCondition {
    pub profile: NetworkConditionProfile,
    #[serde(rename = "downKbps")]
    pub down_kbps: i64,
    #[serde(rename = "upKbps")]
    pub up_kbps: i64,
    #[serde(rename = "latencyMs")]
    pub latency_milliseconds: i64,
    pub loss: f64,
    pub offline: bool,
}

impl NetworkCondition {
    pub const UNLIMITED: Self = Self::canonical(NetworkConditionProfile::Unlimited);

    pub fn new(
        profile: NetworkConditionProfile,
        down_kbps: i64,
        up_kbps: i64,
        latency_milliseconds: i64,
        loss: f64,
        offline: bool,
    ) -> TrailResult<Self> {
        let valid = (0..=100_000_000).contains(&down_kbps)
            && (0..=100_000_000).contains(&up_kbps)
            && (0..=600_000).contains(&latency_milliseconds)
            && loss.is_finite()
            && (0.0..=1.0).contains(&loss)
            && (!offline || (down_kbps == 0 && up_kbps == 0 && latency_milliseconds == 0 && loss == 0.0));
        if !valid {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network condition is invalid."));
        }
        if profile != NetworkConditionProfile::Custom {
            let canonical = Self::canonical_values(profile);
            if canonical.down_kbps != down_kbps
                || canonical.up_kbps != up_kbps
                || canonical.latency_milliseconds != latency_milliseconds
                || canonical.loss != loss
                || canonical.offline != offline
            {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Built-in Network condition values must match their profile.",
                ));
            }
        }
        Ok(Self { profile, down_kbps, up_kbps, latency_milliseconds, loss, offline })
    }

    /// A custom condition without loss, online.
    pub fn custom(down_kbps: i64, up_kbps: i64, latency_milliseconds: i64) -> TrailResult<Self> {
        Self::new(NetworkConditionProfile::Custom, down_kbps, up_kbps, latency_milliseconds, 0.0, false)
    }

    pub fn preset(profile: NetworkConditionProfile) -> TrailResult<Self> {
        if profile == NetworkConditionProfile::Custom {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A custom Network condition requires explicit values.",
            ));
        }
        Ok(Self::canonical(profile))
    }

    const fn canonical(profile: NetworkConditionProfile) -> Self {
        let values = Self::canonical_values(profile);
        Self {
            profile,
            down_kbps: values.down_kbps,
            up_kbps: values.up_kbps,
            latency_milliseconds: values.latency_milliseconds,
            loss: values.loss,
            offline: values.offline,
        }
    }

    const fn canonical_values(profile: NetworkConditionProfile) -> CanonicalValues {
        let (down_kbps, up_kbps, latency_milliseconds, loss, offline) = match profile {
            NetworkConditionProfile::Unlimited => (0, 0, 0, 0.0, false),
            NetworkConditionProfile::Wifi => (40_000, 40_000, 2, 0.0, false),
            NetworkConditionProfile::FourG => (12_000, 12_000, 50, 0.0, false),
            NetworkConditionProfile::ThreeG => (1_500, 1_500, 200, 0.0, false),
            NetworkConditionProfile::Edge => (240, 240, 400, 0.0, false),
            NetworkConditionProfile::Offline => (0, 0, 0, 0.0, true),
            NetworkConditionProfile::Custom => (0, 0, 0, 0.0, false),
        };
        CanonicalValues { down_kbps, up_kbps, latency_milliseconds, loss, offline }
    }
}

impl<'de> Deserialize<'de> for NetworkCondition {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            profile: NetworkConditionProfile,
            #[serde(rename = "downKbps")]
            down_kbps: i64,
            #[serde(rename = "upKbps")]
            up_kbps: i64,
            #[serde(rename = "latencyMs")]
            latency_milliseconds: i64,
            loss: f64,
            offline: bool,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.profile, raw.down_kbps, raw.up_kbps, raw.latency_milliseconds, raw.loss, raw.offline)
            .map_err(|error| serde::de::Error::custom(error.message))
    }
}

/// Authoritative traffic readback. `generation` advances only after a condition was applied.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkConditionState {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    pub condition: NetworkCondition,
    pub generation: u64,
    #[serde(rename = "appConnectivityOnly", skip_serializing_if = "Option::is_none")]
    pub app_connectivity_only: Option<bool>,
}

impl NetworkConditionState {
    /// Only the simulated app's view of connectivity changes. The host sandbox
    /// and the owner-selected loopback port remain unchanged.
    pub fn app_connectivity(traffic_id: &str, offline: bool, generation: u64) -> TrailResult<Self> {
        let profile = if offline { NetworkConditionProfile::Offline } else { NetworkConditionProfile::Unlimited };
        let mut state = Self::new(traffic_id, NetworkCondition::preset(profile)?, generation)?;
        state.app_connectivity_only = Some(true);
        Ok(state)
    }

    pub fn new(traffic_id: impl Into<String>, condition: NetworkCondition, generation: u64) -> TrailResult<Self> {
        let traffic_id = traffic_id.into();
        if traffic_id.is_empty() || traffic_id.len() > 255 || !is_trimmed(&traffic_id) || contains_control(&traffic_id)
        {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network traffic ID is invalid."));
        }
        Ok(Self { traffic_id, condition, generation, app_connectivity_only: None })
    }
}

impl<'de> Deserialize<'de> for NetworkConditionState {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "trafficId")]
            traffic_id: String,
            condition: NetworkCondition,
            generation: u64,
            #[serde(rename = "appConnectivityOnly")]
            app_connectivity_only: Option<bool>,
        }
        let raw = Raw::deserialize(deserializer)?;
        if raw.app_connectivity_only == Some(true)
            && !matches!(raw.condition.profile, NetworkConditionProfile::Offline | NetworkConditionProfile::Unlimited)
        {
            return Err(serde::de::Error::custom("An app connectivity condition must be offline or unlimited."));
        }
        let mut state = Self::new(raw.traffic_id, raw.condition, raw.generation)
            .map_err(|error| serde::de::Error::custom(error.message))?;
        state.app_connectivity_only = raw.app_connectivity_only;
        Ok(state)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connectivity_is_scoped_and_cannot_impersonate_bandwidth_or_latency() {
        let local = NetworkConditionState::app_connectivity("local", true, 1).unwrap();
        let mut object = serde_json::to_value(&local).unwrap();
        assert_eq!(object["appConnectivityOnly"], true);
        assert_eq!(serde_json::from_value::<NetworkConditionState>(object.clone()).unwrap(), local);
        object["condition"] =
            serde_json::to_value(NetworkCondition::preset(NetworkConditionProfile::Wifi).unwrap()).unwrap();
        assert!(serde_json::from_value::<NetworkConditionState>(object).is_err());
    }

    #[test]
    fn built_in_profiles_are_canonical_and_custom_conditions_validate() {
        assert_eq!(NetworkCondition::preset(NetworkConditionProfile::Unlimited).unwrap(), NetworkCondition::UNLIMITED);
        assert_eq!(NetworkCondition::preset(NetworkConditionProfile::Wifi).unwrap().down_kbps, 40_000);
        assert_eq!(NetworkCondition::preset(NetworkConditionProfile::FourG).unwrap().latency_milliseconds, 50);
        assert_eq!(NetworkCondition::preset(NetworkConditionProfile::ThreeG).unwrap().up_kbps, 1_500);
        assert_eq!(NetworkCondition::preset(NetworkConditionProfile::Edge).unwrap().down_kbps, 240);
        assert!(NetworkCondition::preset(NetworkConditionProfile::Offline).unwrap().offline);
        assert!(NetworkCondition::preset(NetworkConditionProfile::Custom).is_err());

        let mismatched =
            NetworkCondition::new(NetworkConditionProfile::Edge, 1_000, 1_000, 10, 0.0, false).unwrap_err();
        assert_eq!(mismatched.message, "Built-in Network condition values must match their profile.");
        let lossy = NetworkCondition::new(NetworkConditionProfile::Custom, 1_000, 1_000, 10, 1.1, false).unwrap_err();
        assert_eq!(lossy.message, "Network condition is invalid.");
    }

    #[test]
    fn condition_state_wire_names_match_the_node_oracle() {
        let state = NetworkConditionState::new(
            "traffic-wire",
            NetworkCondition::preset(NetworkConditionProfile::FourG).unwrap(),
            7,
        )
        .unwrap();
        let object = serde_json::to_value(&state).unwrap();
        assert_eq!(object["trafficId"], "traffic-wire");
        assert_eq!(object["condition"]["profile"], "4g");
        assert_eq!(object["condition"]["latencyMs"], 50);
        assert!(object["condition"].get("latencyMilliseconds").is_none());
        assert_eq!(serde_json::from_value::<NetworkConditionState>(object).unwrap(), state);
    }
}
