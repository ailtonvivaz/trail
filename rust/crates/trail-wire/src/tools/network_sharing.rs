//! Network sharing: `/v0/network-sharing`, its invitations and the `networkSharing` topic.

use time::OffsetDateTime;
use trail_api as api;
use trail_network::{
    NetworkSharingDeviceEntry, NetworkSharingDeviceKind, NetworkSharingInvitation, NetworkSharingIssue,
    NetworkSharingSnapshot,
};

use crate::core::{metadata, wire_date};

same_names!(fn device_kind(NetworkSharingDeviceKind) -> api::NetworkSharingDeviceKind {
    Iphone, Ipad, Android, Other,
});
same_names!(fn issue(NetworkSharingIssue) -> api::NetworkSharingStatusIssue {
    NoLocalNetwork, PortUnavailable,
});

pub fn network_sharing_status_response(
    snapshot: &NetworkSharingSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::NetworkSharingStatus {
    api::NetworkSharingStatus {
        enabled: snapshot.enabled,
        listening: snapshot.listening(),
        issue: snapshot.issue.map(issue),
        port: i64::from(snapshot.port),
        addresses: snapshot.addresses.clone(),
        domains: snapshot.domains.clone(),
        devices: snapshot.devices.iter().map(device).collect(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn network_sharing_invitation_response(
    invitation: NetworkSharingInvitation,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::NetworkSharingInvitation {
    api::NetworkSharingInvitation {
        url: invitation.url,
        expires_at: wire_date(OffsetDateTime::from(invitation.expires_at)),
        metadata: metadata(correlation_id, version),
    }
}

fn device(entry: &NetworkSharingDeviceEntry) -> api::NetworkSharingDevice {
    let device = &entry.device;
    api::NetworkSharingDevice {
        id: device.id.clone(),
        name: device.name.clone(),
        kind: device_kind(device.kind),
        ip_address: device.ip_address.clone(),
        added_at: wire_date(OffsetDateTime::from(device.added_at)),
        last_used_at: device.last_used_at.map(|date| wire_date(OffsetDateTime::from(date))),
        in_use: entry.in_use,
        address_changed: entry.address_changed,
    }
}
