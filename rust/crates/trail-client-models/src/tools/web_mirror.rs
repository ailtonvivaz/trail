//! The web mirror: the page the daemon serves to browsers on this computer, turned on and read the
//! same way by the CLI and the MCP; changes arrive on the `webMirror` topic.

use serde::{Deserialize, Serialize};
use trail_api as api;

crate::wire_enum! {
    TrailWebMirrorIssue {
        PortUnavailable => "port_unavailable",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailWebMirrorStatus {
    /// The person's choice; off by default.
    pub enabled: bool,
    /// The page answers now.
    pub listening: bool,
    /// Why it does not while it is on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub issue: Option<TrailWebMirrorIssue>,
    pub port: i64,
    /// The page's address, only on this computer; present while it answers.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

impl From<api::WebMirrorStatus> for TrailWebMirrorStatus {
    fn from(source: api::WebMirrorStatus) -> Self {
        Self {
            enabled: source.enabled,
            listening: source.listening,
            issue: source.issue.and_then(|value| TrailWebMirrorIssue::from_raw(value.as_str())),
            port: source.port,
            url: source.url,
        }
    }
}
