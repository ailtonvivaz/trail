//! Network sharing: physical devices on the same Wi-Fi open the person's domains through this
//! computer's network and VPN. The same calls back the CLI, the MCP server and the Desktop.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::invalid_output;
use crate::{Timestamp, TrailClientError};

crate::wire_enum! {
    TrailNetworkSharingIssue {
        NoLocalNetwork => "no_local_network",
        PortUnavailable => "port_unavailable",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailNetworkSharingStatus {
    /// The person's choice; off by default.
    pub enabled: bool,
    /// Devices can connect now.
    pub listening: bool,
    /// Why they cannot while sharing is on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub issue: Option<TrailNetworkSharingIssue>,
    pub port: i64,
    /// This computer's local network addresses the proxy listens on.
    pub addresses: Vec<String>,
    /// The hosts that go through this computer: a host name (that host only) or a pattern where
    /// `*` is any characters.
    pub domains: Vec<String>,
    pub devices: Vec<TrailNetworkSharingDevice>,
}

crate::wire_enum! {
    TrailNetworkSharingDeviceKind {
        Iphone => "iphone",
        Ipad => "ipad",
        Android => "android",
        Other => "other",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailNetworkSharingDevice {
    pub id: String,
    /// Its name on the local network, or an Android device's model; absent until it says one.
    /// Untrusted text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub kind: TrailNetworkSharingDeviceKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ip_address: Option<String>,
    pub added_at: Timestamp,
    /// Absent until the device's Wi-Fi settings use its address.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<Timestamp>,
    pub in_use: bool,
    /// It was set up with an address this computer no longer has: it must be added again.
    pub address_changed: bool,
}

/// The link one device opens to be added. A bearer secret: whoever opens it first is added.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailNetworkSharingInvitation {
    pub url: String,
    pub expires_at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TrailNetworkSharingChange {
    /// Turning on needs at least one domain.
    Enabled(bool),
    AddDomain(String),
    /// Removing the last domain turns sharing off.
    RemoveDomain(String),
    RemoveDevice {
        id: String,
    },
}

// --- Wire ---

fn date(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

fn device(
    source: api::NetworkSharingDevice,
) -> Result<TrailNetworkSharingDevice, TrailClientError> {
    Ok(TrailNetworkSharingDevice {
        id: source.id,
        name: source.name,
        kind: TrailNetworkSharingDeviceKind::from_raw(source.kind.as_str())
            .unwrap_or(TrailNetworkSharingDeviceKind::Other),
        ip_address: source.ip_address,
        added_at: date(&source.added_at, "networkSharing.addedAt")?,
        last_used_at: source
            .last_used_at
            .map(|value| date(&value, "networkSharing.lastUsedAt"))
            .transpose()?,
        in_use: source.in_use,
        address_changed: source.address_changed,
    })
}

impl TryFrom<api::NetworkSharingStatus> for TrailNetworkSharingStatus {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkSharingStatus) -> Result<Self, TrailClientError> {
        Ok(Self {
            enabled: source.enabled,
            listening: source.listening,
            issue: source
                .issue
                .and_then(|value| TrailNetworkSharingIssue::from_raw(value.as_str())),
            port: source.port,
            addresses: source.addresses,
            domains: source.domains,
            devices: source
                .devices
                .into_iter()
                .map(device)
                .collect::<Result<_, _>>()?,
        })
    }
}

impl TryFrom<api::NetworkSharingInvitation> for TrailNetworkSharingInvitation {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkSharingInvitation) -> Result<Self, TrailClientError> {
        Ok(Self {
            expires_at: date(&source.expires_at, "networkSharing.expiresAt")?,
            url: source.url,
        })
    }
}

impl From<TrailNetworkSharingChange> for api::NetworkSharingChangeRequest {
    fn from(change: TrailNetworkSharingChange) -> Self {
        let mut request = Self {
            enabled: None,
            add_domain: None,
            remove_domain: None,
            remove_device_id: None,
        };
        match change {
            TrailNetworkSharingChange::Enabled(enabled) => request.enabled = Some(enabled),
            TrailNetworkSharingChange::AddDomain(domain) => request.add_domain = Some(domain),
            TrailNetworkSharingChange::RemoveDomain(domain) => request.remove_domain = Some(domain),
            TrailNetworkSharingChange::RemoveDevice { id } => request.remove_device_id = Some(id),
        }
        request
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sharing_status_and_changes_cross_the_wire() {
        let wire: api::NetworkSharingStatus = serde_json::from_value(json!({
            "enabled": true, "listening": false, "issue": "no_local_network", "port": 8899,
            "addresses": ["192.0.2.10"], "domains": ["*.example.com"],
            "devices": [{"id": "one", "kind": "iphone", "addedAt": "2026-01-02T03:04:05Z",
                         "inUse": false, "addressChanged": true}],
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let status = TrailNetworkSharingStatus::try_from(wire).unwrap();
        assert_eq!(status.issue, Some(TrailNetworkSharingIssue::NoLocalNetwork));
        assert_eq!(
            serde_json::to_string(&status.devices[0]).unwrap(),
            r#"{"id":"one","kind":"iphone","addedAt":"2026-01-02T03:04:05Z","inUse":false,"addressChanged":true}"#
        );

        let request =
            api::NetworkSharingChangeRequest::from(TrailNetworkSharingChange::RemoveDevice {
                id: "one".into(),
            });
        assert_eq!(
            serde_json::to_value(request).unwrap(),
            json!({"removeDeviceId": "one"})
        );
    }
}
