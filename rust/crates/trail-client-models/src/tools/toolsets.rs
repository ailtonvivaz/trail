//! Toolsets: which groups of tools are enabled in this installation, one document in the daemon
//! read and changed the same way by the Desktop, the CLI and the MCP; changes arrive on the
//! `toolsets` topic.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};
use trail_api as api;

crate::wire_enum! {
    /// A group of tools that can be switched on or off.
    TrailToolset {
        // The loop (snapshot, gestures, waits, screenshot), devices and apps. Fixed: always enabled.
        Basic => "basic",
        // Device management, wireless, fold/rotation, permissions, biometrics, region,
        // accessibility settings, app erase/export.
        Device => "device",
        // Accessibility tree, app data, deep links, clipboard.
        Inspector => "inspector",
        // Screen reader.
        ScreenReader => "screen-reader",
        // Location and camera.
        LocationCamera => "location-camera",
        // Proxy, traffic, flows, conditions, network sharing, React Native.
        Network => "network",
        // Logs, crashes, performance, state-change waits.
        Logs => "logs",
        // Video/capture library, scenarios.
        Capture => "capture",
        // Daemon, doctor, diagnostics, quit settings, stream, remote access, command link,
        // simulator services.
        Advanced => "advanced",
    }
}

/// The enabled toolsets; always contains `basic`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrailToolsetSettings {
    pub enabled: BTreeSet<TrailToolset>,
}

impl TrailToolsetSettings {
    /// `basic` is added whatever is passed.
    pub fn new(enabled: impl IntoIterator<Item = TrailToolset>) -> Self {
        let mut enabled: BTreeSet<TrailToolset> = enabled.into_iter().collect();
        enabled.insert(TrailToolset::Basic);
        Self { enabled }
    }
}

impl Default for TrailToolsetSettings {
    /// The daemon's defaults, also what a client assumes before its first reading: only `basic`.
    fn default() -> Self {
        Self::new([])
    }
}

/// An id this client does not know (a newer daemon) is skipped.
impl From<api::ToolsetsResponse> for TrailToolsetSettings {
    fn from(source: api::ToolsetsResponse) -> Self {
        Self::new(
            source
                .enabled
                .iter()
                .filter_map(|id| TrailToolset::from_raw(id)),
        )
    }
}

impl TrailToolsetSettings {
    /// The ids as a request carries them: catalog order, `basic` forced in.
    pub fn ids(enabled: &BTreeSet<TrailToolset>) -> Vec<String> {
        TrailToolset::ALL
            .iter()
            .filter(|toolset| enabled.contains(toolset) || **toolset == TrailToolset::Basic)
            .map(|toolset| toolset.as_str().to_owned())
            .collect()
    }

    /// The request that replaces the enabled toolsets.
    pub fn set_request(enabled: &BTreeSet<TrailToolset>) -> api::ToolsetsRequest {
        api::ToolsetsRequest {
            enabled: Self::ids(enabled),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_values_match_the_wire_ids() {
        let ids: Vec<&str> = TrailToolset::ALL.iter().map(TrailToolset::as_str).collect();
        assert_eq!(
            ids,
            [
                "basic",
                "device",
                "inspector",
                "screen-reader",
                "location-camera",
                "network",
                "logs",
                "capture",
                "advanced",
            ]
        );
    }

    #[test]
    fn settings_always_contain_basic() {
        assert_eq!(
            TrailToolsetSettings::new([TrailToolset::Logs]).enabled,
            BTreeSet::from([TrailToolset::Basic, TrailToolset::Logs])
        );
        assert_eq!(
            TrailToolsetSettings::default().enabled,
            BTreeSet::from([TrailToolset::Basic])
        );
    }

    #[test]
    fn ids_go_out_in_catalog_order_with_basic_forced_in() {
        let enabled = BTreeSet::from([TrailToolset::Advanced, TrailToolset::Device]);
        assert_eq!(
            TrailToolsetSettings::ids(&enabled),
            ["basic", "device", "advanced"]
        );
    }

    #[test]
    fn a_response_skips_ids_this_client_does_not_know() {
        let response: api::ToolsetsResponse = serde_json::from_str(
            r#"{"enabled":["device","screen-reader","future-thing"],
                "metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#,
        )
        .unwrap();
        assert_eq!(
            TrailToolsetSettings::from(response).enabled,
            BTreeSet::from([
                TrailToolset::Basic,
                TrailToolset::Device,
                TrailToolset::ScreenReader
            ])
        );
    }
}
