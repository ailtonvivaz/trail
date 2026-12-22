//! Quit settings: what quitting does, one document in the daemon read and changed the same way by
//! the Desktop, the CLI and the MCP; changes arrive on the `quitSettings` topic.

use serde::{Deserialize, Serialize};
use trail_api as api;

crate::wire_enum! {
    /// What happens to the devices Trail started when Trail quits completely.
    TrailQuitDevicesPolicy {
        Ask => "ask",
        ShutDown => "shutDown",
        KeepRunning => "keepRunning",
    }
}

/// What quitting does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailQuitSettings {
    /// True: Quit in Trail Desktop (⌘Q) closes only the Desktop; Trail stays in the menu bar and
    /// the CLI and the MCP keep working. False: it quits Trail completely.
    pub keep_in_menu_bar: bool,
    pub devices_on_quit: TrailQuitDevicesPolicy,
}

impl Default for TrailQuitSettings {
    /// The daemon's defaults, also what a client assumes before its first reading.
    fn default() -> Self {
        Self {
            keep_in_menu_bar: true,
            devices_on_quit: TrailQuitDevicesPolicy::Ask,
        }
    }
}

impl From<api::QuitDevicesPolicy> for TrailQuitDevicesPolicy {
    fn from(source: api::QuitDevicesPolicy) -> Self {
        match source {
            api::QuitDevicesPolicy::Ask => Self::Ask,
            api::QuitDevicesPolicy::ShutDown => Self::ShutDown,
            api::QuitDevicesPolicy::KeepRunning => Self::KeepRunning,
        }
    }
}

impl From<TrailQuitDevicesPolicy> for api::QuitDevicesPolicy {
    fn from(source: TrailQuitDevicesPolicy) -> Self {
        match source {
            TrailQuitDevicesPolicy::Ask => Self::Ask,
            TrailQuitDevicesPolicy::ShutDown => Self::ShutDown,
            TrailQuitDevicesPolicy::KeepRunning => Self::KeepRunning,
        }
    }
}

impl From<api::QuitSettingsResponse> for TrailQuitSettings {
    fn from(source: api::QuitSettingsResponse) -> Self {
        Self {
            keep_in_menu_bar: source.keep_in_menu_bar,
            devices_on_quit: source.devices_on_quit.into(),
        }
    }
}

impl TrailQuitSettings {
    /// The request that changes the fields given; `None` leaves a field as it is.
    pub fn change_request(
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<TrailQuitDevicesPolicy>,
    ) -> api::QuitSettingsChangeRequest {
        api::QuitSettingsChangeRequest {
            keep_in_menu_bar,
            devices_on_quit: devices_on_quit.map(Into::into),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_response_maps_to_settings_and_back_to_a_change() {
        let response: api::QuitSettingsResponse = serde_json::from_str(
            r#"{"keepInMenuBar":false,"devicesOnQuit":"shutDown",
                "metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#,
        )
        .unwrap();
        let settings = TrailQuitSettings::from(response);
        assert_eq!(
            serde_json::to_string(&settings).unwrap(),
            r#"{"keepInMenuBar":false,"devicesOnQuit":"shutDown"}"#
        );
        let request = TrailQuitSettings::change_request(None, Some(settings.devices_on_quit));
        assert_eq!(
            serde_json::to_string(&request).unwrap(),
            r#"{"devicesOnQuit":"shutDown"}"#
        );
    }
}
