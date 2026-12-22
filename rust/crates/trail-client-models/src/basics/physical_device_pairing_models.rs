//! Pairing a physical device without a cable: the QR code the host shows, or the code the device
//! shows.

use serde::{Deserialize, Serialize};
use trail_base::DevicePlatform;

use super::{ResponseMetadata, SafeDiagnostic, Timestamp};

crate::wire_enum! {
    PhysicalDevicePairingMethod {
        Qr => "qr",
        Code => "code",
    }
}

crate::wire_enum! {
    /// Where one pairing attempt is. Terminal: `connected`, `pairedNotConnected`, `failed`,
    /// `cancelled`, `expired`.
    PhysicalDevicePairingState {
        WaitingForScan => "waitingForScan",
        Discovering => "discovering",
        Pairing => "pairing",
        Paired => "paired",
        Connecting => "connecting",
        Connected => "connected",
        // Paired, but the device announced no route: it needs the `IP address & port` its wireless
        // debugging screen shows (`connectPhysicalDevice`).
        PairedNotConnected => "pairedNotConnected",
        Failed => "failed",
        Cancelled => "cancelled",
        Expired => "expired",
    }
}

impl PhysicalDevicePairingState {
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Connected
                | Self::PairedNotConnected
                | Self::Failed
                | Self::Cancelled
                | Self::Expired
        )
    }
}

/// One pairing attempt, as the `devicePairings` topic and every reply show it. It never carries the
/// pairing code or the QR payload.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhysicalDevicePairing {
    pub id: String,
    pub platform: DevicePlatform,
    pub method: PhysicalDevicePairingMethod,
    pub state: PhysicalDevicePairingState,
    /// The device, from `paired` on.
    #[serde(rename = "deviceID", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    /// Why the attempt failed or expired, and what the user does at `pairedNotConnected`. The `code`
    /// is stable (`pairing_rejected`, `adb_local_network_denied`, `pairing_expired`…).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    #[serde(rename = "startedAt")]
    pub started_at: Timestamp,
    /// When a waiting attempt gives up.
    #[serde(rename = "expiresAt")]
    pub expires_at: Timestamp,
}

/// An attempt and, while a QR pairing waits for the scan, the text of its QR code. The payload is a
/// secret that works once, for about two minutes, on the local network: draw it, never log or store
/// it. The type is deliberately not serializable and prints without it.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct PhysicalDevicePairingTicket {
    pub pairing: PhysicalDevicePairing,
    pub qr_payload: Option<String>,
    pub metadata: ResponseMetadata,
}

impl std::fmt::Display for PhysicalDevicePairingTicket {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "PhysicalDevicePairingTicket(pairing: {}, state: {})",
            self.pairing.id, self.pairing.state
        )
    }
}

impl std::fmt::Debug for PhysicalDevicePairingTicket {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(self, formatter)
    }
}

/// The attempts of the `devicePairings` topic: running ones and those that ended in the last minute.
/// No secrets.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhysicalDevicePairingList {
    pub pairings: Vec<PhysicalDevicePairing>,
    pub metadata: ResponseMetadata,
}

/// The answer to connecting, disconnecting or "Use over Wi‑Fi": the device whose route is up, when
/// it identified itself (absent for a disconnection).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhysicalDeviceConnectionResult {
    #[serde(rename = "deviceID", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    pub metadata: ResponseMetadata,
}
