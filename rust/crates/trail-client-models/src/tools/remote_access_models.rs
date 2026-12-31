//! Remote access to this Mac's daemon, as the Desktop, the CLI and the MCP read it.

use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::{Timestamp, TrailClientError, wire_timestamp};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemoteAccessStatus {
    pub enabled: bool,
    /// Whether the remote listener accepts connections now.
    pub listening: bool,
    /// Whether macOS denies Trail the Local Network while remote access is on: Trail Mobile cannot
    /// find this Mac until the person allows Trail in System Settings › Privacy & Security › Local Network.
    #[serde(rename = "localNetworkDenied", default)]
    pub local_network_denied: bool,
    pub port: i64,
    /// This Mac's local network addresses, while remote access is on.
    pub addresses: Vec<String>,
    #[serde(rename = "daemonId")]
    pub daemon_id: String,
    /// SHA-256 (lowercase hex) of the daemon's authority certificate, which clients pin.
    pub fingerprint: String,
    #[serde(rename = "pairingSession", skip_serializing_if = "Option::is_none")]
    pub pairing_session: Option<TrailRemotePairingSession>,
    #[serde(rename = "pendingRequests")]
    pub pending_requests: Vec<TrailRemotePairingRequest>,
    pub clients: Vec<TrailRemoteClient>,
    /// Devices that paired by QR in the last ten minutes and are still paired:
    /// the Mac's "paired" notice, with Forget.
    #[serde(rename = "recentDirectPairings", default)]
    pub recent_direct_pairings: Vec<TrailRemoteDirectPairing>,
    /// Whether nearby pairing is accepted now.
    #[serde(rename = "nearbyPairing", default)]
    pub nearby_pairing: TrailRemoteNearbyPairingState,
}

crate::wire_enum! {
    /// Which secret a pairing window issues. The Mac tells them apart by the secret
    /// that arrives: a device that scans the QR pairs directly, one that uses the copied link waits
    /// for the code and the person's approval.
    TrailRemotePairingSecretKind {
        Qr => "qr",
        Link => "link",
    }
}

crate::wire_enum! {
    /// How a pairing request came in.
    TrailRemotePairingKind {
        Qr => "qr",
        Link => "link",
        Nearby => "nearby",
    }
}

/// An open pairing window: what the QR encodes, valid once until `expires_at`. Only
/// the call that opened the window returns it: the status read never carries it, because a
/// `qr` secret pairs a device with no approval.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemotePairingSession {
    #[serde(rename = "sessionId")]
    pub session_id: String,
    #[serde(rename = "expiresAt")]
    pub expires_at: Timestamp,
    /// `qr` unless the window was opened for "Copy Link".
    pub kind: TrailRemotePairingSecretKind,
    /// `https://gettrail.dev/pair#...`, the QR's content (every field in the fragment). It carries
    /// the one-time secret: show it, never log it.
    #[serde(rename = "pairingURL")]
    pub pairing_url: String,
}

/// A device that paired by scanning the QR, for the Mac's notice.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemoteDirectPairing {
    #[serde(rename = "requestId")]
    pub request_id: String,
    #[serde(rename = "clientId")]
    pub client_id: String,
    #[serde(rename = "deviceName")]
    pub device_name: String,
    #[serde(rename = "deviceModel")]
    pub device_model: String,
    /// Source address of the device's request.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    #[serde(rename = "pairedAt")]
    pub paired_at: Timestamp,
}

/// Whether the Mac takes a nearby pairing request now: an approver must be
/// present (the Desktop reads the status as one) and the pause three refusals started must be over.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailRemoteNearbyPairingState {
    pub accepting: bool,
    #[serde(rename = "approverPresent")]
    pub approver_present: bool,
    #[serde(rename = "pausedUntil", skip_serializing_if = "Option::is_none")]
    pub paused_until: Option<Timestamp>,
}

/// An iPhone or iPad waiting for the person on the Mac to allow it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemotePairingRequest {
    #[serde(rename = "requestId")]
    pub request_id: String,
    #[serde(rename = "deviceName")]
    pub device_name: String,
    #[serde(rename = "deviceModel")]
    pub device_model: String,
    /// Only link requests have a comparison code on this surface.
    #[serde(rename = "confirmationCode", default, skip_serializing_if = "String::is_empty")]
    pub confirmation_code: String,
    #[serde(rename = "requestedAt")]
    pub requested_at: Timestamp,
    /// `link` or `nearby` (a QR request never waits); absent reads as `link`.
    #[serde(default = "link_kind")]
    pub kind: TrailRemotePairingKind,
    /// Source address of the device's request, to judge one the person did not start.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    /// An approver already put this request in front of the person at the Mac.
    /// Only the Desktop can show the nearby code.
    #[serde(default = "shown_when_absent")]
    pub shown: bool,
    /// The Mac accepted the nearby code. This does not grant access.
    #[serde(rename = "codeVerified", default, skip_serializing_if = "Option::is_none")]
    pub code_verified: Option<bool>,
}

fn link_kind() -> TrailRemotePairingKind {
    TrailRemotePairingKind::Link
}

fn shown_when_absent() -> bool {
    true
}

/// A paired iPhone or iPad.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemoteClient {
    #[serde(rename = "clientId")]
    pub client_id: String,
    #[serde(rename = "deviceName")]
    pub device_name: String,
    #[serde(rename = "deviceModel")]
    pub device_model: String,
    #[serde(rename = "pairedAt")]
    pub paired_at: Timestamp,
    #[serde(rename = "lastSeenAt", skip_serializing_if = "Option::is_none")]
    pub last_seen_at: Option<Timestamp>,
    /// When the device's current certificate stops working. A device in use
    /// renews it long before; one past this date pairs again.
    #[serde(rename = "certificateExpiresAt", skip_serializing_if = "Option::is_none")]
    pub certificate_expires_at: Option<Timestamp>,
}

/// A paired device's renewed client certificate.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailRemoteClientCertificate {
    pub certificate_der: Vec<u8>,
    pub expires_at: Timestamp,
}

/// What a device gets back when it asks to pair: the request to follow and the six-digit code
/// it shows, for the person at the Mac to compare.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailRemotePairingTicket {
    #[serde(rename = "requestID")]
    pub request_id: String,
    #[serde(rename = "confirmationCode")]
    pub confirmation_code: String,
    /// `qr` when the secret was the QR's: the Mac pairs the device without a code.
    pub kind: TrailRemotePairingKind,
}

/// The Mac's answer to a nearby pairing request: the request to follow and its
/// commitment to the Mac's nonce, which the reveal opens.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailNearbyPairingTicket {
    pub request_id: String,
    pub daemon_id: String,
    pub mac_name: String,
    /// `SHA-256("trail.pair.commit.v1" ‖ fp ‖ kh ‖ Nm)`, 32 bytes.
    pub commitment: Vec<u8>,
    /// When the request expires if the device has not revealed its nonce.
    pub expires_at: Timestamp,
}

crate::wire_enum! {
    TrailRemotePairingOutcomeState {
        /// A nearby request that waits for the device's nonce.
        AwaitingReveal => "awaitingReveal",
        Pending => "pending",
        Allowed => "allowed",
        Refused => "refused",
        Expired => "expired",
    }
}

/// Where a device's pairing request stands; once allowed, its client ID and certificate.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailRemotePairingOutcome {
    #[serde(rename = "requestID")]
    pub request_id: String,
    pub state: TrailRemotePairingOutcomeState,
    #[serde(rename = "clientID", skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    /// The issued client certificate, DER.
    #[serde(rename = "certificateDER", default, skip_serializing_if = "Option::is_none", with = "base64_data")]
    pub certificate_der: Option<Vec<u8>>,
    /// The Mac put the request in front of its person. The device shows its
    /// code only once this is true; absent counts as shown.
    pub shown: bool,
}

mod base64_data {
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD;
    use serde::{Deserialize, Deserializer, Serializer};

    pub(super) fn serialize<S: Serializer>(data: &Option<Vec<u8>>, serializer: S) -> Result<S::Ok, S::Error> {
        match data {
            Some(data) => serializer.serialize_str(&STANDARD.encode(data)),
            None => serializer.serialize_none(),
        }
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<Vec<u8>>, D::Error> {
        Option::<String>::deserialize(deserializer)?
            .map(|text| STANDARD.decode(text).map_err(serde::de::Error::custom))
            .transpose()
    }
}

/// When a paired device asks its Mac for a fresh client certificate. A certificate lasts 90 days
/// and the Mac refuses an expired one, so a device renews early and often: each renewal restarts
/// the 90 days, and a device that connects at least once in that time never pairs again.
pub struct TrailRemoteCertificateRenewal;

impl TrailRemoteCertificateRenewal {
    /// A certificate older than this is renewed at the next connection.
    pub const INTERVAL: Duration = Duration::from_secs(7 * 24 * 3_600);

    /// Whether to renew now. `renewed_at` is when this device last received a certificate (pairing
    /// counts); absent when unknown, which renews.
    pub fn is_due(renewed_at: Option<Timestamp>, now: Timestamp) -> bool {
        let Some(renewed_at) = renewed_at else {
            return true;
        };
        // A clock set back must not postpone renewal forever.
        now.0 - renewed_at.0 >= Self::INTERVAL || renewed_at > now
    }
}

// Reading the wire.

impl From<TrailRemotePairingSecretKind> for trail_api::RemotePairingSecretKind {
    fn from(source: TrailRemotePairingSecretKind) -> Self {
        match source {
            TrailRemotePairingSecretKind::Qr => Self::Qr,
            TrailRemotePairingSecretKind::Link => Self::Link,
        }
    }
}

/// The body that opens a pairing window. It is always sent, never left empty.
impl From<TrailRemotePairingSecretKind> for trail_api::RemotePairingSessionRequest {
    fn from(kind: TrailRemotePairingSecretKind) -> Self {
        Self { kind: Some(kind.into()) }
    }
}

impl TrailRemotePairingRequest {
    /// The stage a person or agent can report without disclosing the nearby code.
    pub fn nearby_progress(&self) -> Option<&'static str> {
        if self.kind != TrailRemotePairingKind::Nearby {
            return None;
        }
        Some(match (self.shown, self.code_verified) {
            (true, Some(true)) => "code verified, awaiting approval in Trail Desktop",
            (true, Some(false)) => "waiting for code entry in Trail Mobile",
            _ => "review in Trail Desktop",
        })
    }

    /// The body that allows or refuses the request; `code` is checked when present.
    pub fn decision_request(
        request_id: impl Into<String>,
        allow: bool,
        code: Option<String>,
    ) -> trail_api::RemotePairingDecisionRequest {
        trail_api::RemotePairingDecisionRequest {
            request_id: request_id.into(),
            decision: if allow {
                trail_api::RemotePairingDecisionRequestDecision::Allow
            } else {
                trail_api::RemotePairingDecisionRequestDecision::Refuse
            },
            code,
        }
    }
}

impl TryFrom<trail_api::RemotePairingSession> for TrailRemotePairingSession {
    type Error = TrailClientError;

    fn try_from(source: trail_api::RemotePairingSession) -> Result<Self, TrailClientError> {
        Ok(Self {
            expires_at: wire_timestamp(&source.expires_at, "expiresAt")?,
            kind: match source.kind {
                Some(trail_api::RemotePairingSecretKind::Link) => TrailRemotePairingSecretKind::Link,
                Some(trail_api::RemotePairingSecretKind::Qr) | None => TrailRemotePairingSecretKind::Qr,
            },
            session_id: source.session_id,
            pairing_url: source.pairing_url,
        })
    }
}

impl TryFrom<trail_api::RemoteAccessStatus> for TrailRemoteAccessStatus {
    type Error = TrailClientError;

    fn try_from(source: trail_api::RemoteAccessStatus) -> Result<Self, TrailClientError> {
        let pending_requests = source
            .pending_requests
            .into_iter()
            .map(|request| {
                use trail_api::RemotePairingRequestKind as Wire;
                let kind = match request.kind {
                    Some(Wire::Qr) => TrailRemotePairingKind::Qr,
                    Some(Wire::Nearby) => TrailRemotePairingKind::Nearby,
                    Some(Wire::Link) | None => TrailRemotePairingKind::Link,
                };
                Ok(TrailRemotePairingRequest {
                    requested_at: wire_timestamp(&request.requested_at, "requestedAt")?,
                    kind,
                    shown: request.shown.unwrap_or(kind == TrailRemotePairingKind::Link),
                    code_verified: request.code_verified,
                    request_id: request.request_id,
                    device_name: request.device_name,
                    device_model: request.device_model,
                    confirmation_code: if kind == TrailRemotePairingKind::Link {
                        request.confirmation_code
                    } else {
                        String::new()
                    },
                    origin: request.origin,
                })
            })
            .collect::<Result<_, TrailClientError>>()?;
        let optional_time =
            |text: Option<String>, field: &str| text.map(|text| wire_timestamp(&text, field)).transpose();
        let clients = source
            .clients
            .into_iter()
            .map(|client| {
                Ok(TrailRemoteClient {
                    paired_at: wire_timestamp(&client.paired_at, "pairedAt")?,
                    last_seen_at: optional_time(client.last_seen_at, "lastSeenAt")?,
                    certificate_expires_at: optional_time(client.certificate_expires_at, "certificateExpiresAt")?,
                    client_id: client.client_id,
                    device_name: client.device_name,
                    device_model: client.device_model,
                })
            })
            .collect::<Result<_, TrailClientError>>()?;
        let recent_direct_pairings = source
            .recent_direct_pairings
            .unwrap_or_default()
            .into_iter()
            .map(|pairing| {
                Ok(TrailRemoteDirectPairing {
                    paired_at: wire_timestamp(&pairing.paired_at, "pairedAt")?,
                    request_id: pairing.request_id,
                    client_id: pairing.client_id,
                    device_name: pairing.device_name,
                    device_model: pairing.device_model,
                    origin: pairing.origin,
                })
            })
            .collect::<Result<_, TrailClientError>>()?;
        let nearby_pairing = match source.nearby_pairing {
            Some(state) => TrailRemoteNearbyPairingState {
                accepting: state.accepting,
                approver_present: state.approver_present,
                paused_until: optional_time(state.paused_until, "pausedUntil")?,
            },
            None => TrailRemoteNearbyPairingState::default(),
        };
        Ok(Self {
            enabled: source.enabled,
            listening: source.listening.unwrap_or(false),
            local_network_denied: source.local_network_denied.unwrap_or(false),
            port: source.port,
            addresses: source.addresses,
            daemon_id: source.daemon_id,
            fingerprint: source.fingerprint,
            pairing_session: source.pairing_session.map(TrailRemotePairingSession::try_from).transpose()?,
            pending_requests,
            clients,
            recent_direct_pairings,
            nearby_pairing,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absent_optional_fields_of_a_status_take_their_defaults() {
        let status: TrailRemoteAccessStatus = serde_json::from_value(serde_json::json!({
            "enabled": true, "listening": true, "port": 1, "addresses": ["192.0.2.1"],
            "daemonId": "d", "fingerprint": "f", "clients": [],
            "pendingRequests": [{
                "requestId": "r", "deviceName": "Ada", "deviceModel": "iPhone",
                "confirmationCode": "123456", "requestedAt": "2026-01-02T03:04:05Z"
            }]
        }))
        .unwrap();
        assert!(!status.local_network_denied);
        assert!(status.recent_direct_pairings.is_empty());
        assert_eq!(status.nearby_pairing, TrailRemoteNearbyPairingState::default());
        assert_eq!(status.pending_requests[0].kind, TrailRemotePairingKind::Link);
        assert!(status.pending_requests[0].shown);
    }

    #[test]
    fn a_certificate_is_written_in_base64() {
        let outcome = TrailRemotePairingOutcome {
            request_id: "r".to_owned(),
            state: TrailRemotePairingOutcomeState::Allowed,
            client_id: Some("c".to_owned()),
            certificate_der: Some(vec![1]),
            shown: true,
        };
        let printed = serde_json::to_value(&outcome).unwrap();
        assert_eq!(printed["certificateDER"], "AQ==");
        assert_eq!(printed["requestID"], "r");
        assert_eq!(serde_json::from_value::<TrailRemotePairingOutcome>(printed).unwrap(), outcome);
    }

    #[test]
    fn a_certificate_is_renewed_when_old_unknown_or_from_the_future() {
        let at = |seconds| Timestamp::from_unix_seconds(seconds).unwrap();
        let week = 7 * 24 * 3_600;
        let due = TrailRemoteCertificateRenewal::is_due;
        assert!(due(None, at(0)));
        assert!(due(Some(at(0)), at(week)));
        assert!(!due(Some(at(1)), at(week)));
        assert!(due(Some(at(10)), at(9)));
    }
}
