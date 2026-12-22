//! Pairing a physical device without a cable, and turning its Wi-Fi on through one.

use std::fmt;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::{DeviceId, DevicePlatform, EventStream, TrailResult};

use crate::{DeviceDiscoveryProvider, DiagnosticField, SafeDiagnostic};

string_enum! {
    /// How the user pairs a physical device that is not on a cable: scanning the QR code the host
    /// shows, or typing the code the device shows.
    pub enum PhysicalDevicePairingMethod {
        Qr = "qr",
        Code = "code",
    }
}

string_enum! {
    /// Where one pairing attempt is. Terminal: `connected`, `pairedNotConnected`, `failed`,
    /// `cancelled`, `expired`.
    pub enum PhysicalDevicePairingState {
        /// QR: the code is shown and the device has not read it yet.
        WaitingForScan = "waitingForScan",
        /// Code, without an address: looking for the device's pairing service on the network.
        Discovering = "discovering",
        Pairing = "pairing",
        /// The device trusts this host. The device identity is known from here on.
        Paired = "paired",
        /// Waiting for the device's wireless route to show up.
        Connecting = "connecting",
        Connected = "connected",
        /// Paired, but the device did not announce a connection route: the user gives its
        /// `IP address & Port`, and the host connects to it.
        PairedNotConnected = "pairedNotConnected",
        Failed = "failed",
        Cancelled = "cancelled",
        Expired = "expired",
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

/// A secret the user types or the host generates for one pairing (the 6-digit code of the device's
/// pairing screen, the QR password). It never prints, logs, encodes or compares: the adapter that
/// sends it reads it with `with_value`, once.
#[derive(Clone)]
pub struct PhysicalDevicePairingSecret(String);

impl PhysicalDevicePairingSecret {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    pub fn with_value<R>(&self, body: impl FnOnce(&str) -> R) -> R {
        body(&self.0)
    }
}

impl fmt::Display for PhysicalDevicePairingSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

impl fmt::Debug for PhysicalDevicePairingSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

/// A request to pair a device. `code` belongs to `method == Code`; `address` is the device's pairing
/// `IP address & Port`, optional for a code (the host looks for the device otherwise) and ignored by
/// a QR.
#[derive(Debug, Clone)]
pub struct PhysicalDevicePairingRequest {
    pub platform: DevicePlatform,
    pub method: PhysicalDevicePairingMethod,
    pub code: Option<PhysicalDevicePairingSecret>,
    pub address: Option<String>,
}

/// One pairing attempt. It carries no secret: not the code, not the QR payload.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhysicalDevicePairing {
    pub id: String,
    pub platform: DevicePlatform,
    pub method: PhysicalDevicePairingMethod,
    pub state: PhysicalDevicePairingState,
    /// The device, from `paired` on (the pairing answer names it).
    #[serde(rename = "deviceID", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<DeviceId>,
    /// Why the attempt failed or expired, and what to tell the user at `pairedNotConnected`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    #[serde(with = "crate::dates")]
    pub started_at: OffsetDateTime,
    /// When a waiting attempt gives up.
    #[serde(with = "crate::dates")]
    pub expires_at: OffsetDateTime,
}

/// The attempt, with the QR payload for the client that started it while the device has not read the
/// code. The payload is a secret: only the caller of `start_pairing` and the reads of that attempt
/// see it, never an observation, a log or a diagnostic.
#[derive(Clone)]
pub struct PhysicalDevicePairingTicket {
    pub pairing: PhysicalDevicePairing,
    pub qr_payload: Option<String>,
}

impl PhysicalDevicePairingTicket {
    pub fn new(pairing: PhysicalDevicePairing, qr_payload: Option<String>) -> Self {
        Self {
            pairing,
            qr_payload,
        }
    }
}

impl fmt::Display for PhysicalDevicePairingTicket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "PhysicalDevicePairingTicket(pairing: {})",
            self.pairing.id
        )
    }
}

impl fmt::Debug for PhysicalDevicePairingTicket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

string_enum! {
    /// Stable `SafeDiagnostic.code` values of a failed pairing or wireless connection.
    pub enum PhysicalDevicePairingDiagnostic {
        AdbServerUnavailable = "adb_server_unavailable",
        AdbMdnsUnavailable = "adb_mdns_unavailable",
        /// The QR was not read, or no pairing service answers for the code.
        PairingServiceNotFound = "pairing_service_not_found",
        /// More than one device offers pairing; the user gives the address.
        PairingServiceAmbiguous = "pairing_service_ambiguous",
        /// The device refused: wrong or expired code.
        PairingRejected = "pairing_rejected",
        ConnectFailed = "connect_failed",
        /// The wait for the QR ended without a scan.
        PairingExpired = "pairing_expired",
        PairingCancelled = "pairing_cancelled",
        /// The system answered "No route to host": Trail (and the adb server it started) has no Local
        /// Network permission, or the device is off this network. Allow Local Network for Trail in
        /// System Settings, then `adb kill-server` so Trail starts it again (Trail never stops it).
        LocalNetworkDenied = "adb_local_network_denied",
        /// Paired, but the device announced no route: give `IP address & Port`.
        ConnectionAddressNeeded = "wireless_connection_address_needed",
        /// The address is not `IPv4:port` or `[IPv6]:port`.
        InvalidAddress = "wireless_invalid_address",
        /// "Use over Wi‑Fi" asked the device to turn wireless debugging on and no route appeared in
        /// time.
        WirelessRouteTimeout = "wireless_route_timeout",
        /// The device did not take the wireless debugging setting from the cable.
        WirelessEnableFailed = "wireless_enable_failed",
        /// The device has no usable USB route to turn wireless debugging on through.
        WirelessNeedsCable = "wireless_needs_cable",
    }
}

impl PhysicalDevicePairingDiagnostic {
    pub fn diagnostic(
        self,
        message: impl Into<String>,
        fields: Vec<DiagnosticField>,
    ) -> SafeDiagnostic {
        SafeDiagnostic::new(self.as_str(), message, fields)
    }
}

/// Platform capability of a Session adapter whose physical devices Trail can switch to Wi‑Fi from
/// their cable: "Use over Wi‑Fi" (`trail devices wifi`, `connect_device` operation `wifi_on_device`,
/// the Desktop's offer). Narrower than pairing on purpose: an iPhone has no pairing flow (it trusts
/// the host once), only switches the cable can turn on, so it offers this alone.
///
/// Never called by the adapter itself: only an explicit request turns anything on (the plug policy
/// has its own switch, `WirelessOnPlugPolicy`).
#[async_trait]
pub trait PhysicalDeviceWirelessUsing: DeviceDiscoveryProvider {
    /// Turns the device's wireless connection on through its cable. Android waits for the device's
    /// wireless route before returning; an iPhone returns once the switches are on, and the route
    /// follows on the device catalog when the phone announces itself on the network. A device with no
    /// cable is `device_not_ready` (`wireless_needs_cable`).
    async fn use_wireless_connection(&self, device_id: &DeviceId) -> TrailResult<()>;
}

/// Platform capability of a Session adapter whose devices are paired and connected over the network
/// without a cable. Host-level (no Session): the platform's own bridge does the work, and the result
/// shows up in the adapter's device catalog as a new route of the device.
///
/// The pairing secret lives only in the adapter's memory while the attempt runs. Neither the attempts
/// it lists nor anything it logs carries it.
#[async_trait]
pub trait PhysicalDevicePairingAdapter: PhysicalDeviceWirelessUsing {
    /// Starts one attempt and returns at once; the state moves on `pairing_changes()`.
    async fn start_pairing(
        &self,
        request: PhysicalDevicePairingRequest,
    ) -> TrailResult<PhysicalDevicePairingTicket>;

    /// Ends a waiting attempt (`cancelled`). A terminal attempt is returned as it is.
    async fn cancel_pairing(&self, id: &str) -> TrailResult<PhysicalDevicePairing>;

    /// One attempt, with its QR payload while it waits for the scan; `None` once it left the list.
    async fn pairing_ticket(&self, id: &str) -> Option<PhysicalDevicePairingTicket>;

    /// Every attempt that is running or ended recently (terminal ones stay about a minute), without
    /// secrets.
    async fn pairings(&self) -> Vec<PhysicalDevicePairing>;

    /// Signals each time `pairings()` may have changed.
    fn pairing_changes(&self) -> EventStream<()>;

    /// Connects to a device that is already paired, by the address its wireless debugging screen
    /// shows. Returns the device when the platform names it.
    async fn connect(&self, address: &str) -> TrailResult<Option<DeviceId>>;

    /// Removes the wireless route at `address`. The device stays paired.
    async fn disconnect(&self, address: &str) -> TrailResult<()>;

    /// Removes every wireless route of the device; the device stays paired; a device without one is
    /// not an error.
    async fn disconnect_wireless(&self, device_id: &DeviceId) -> TrailResult<()>;
}

/// Host-level evidence used by wireless Android tools and the connection inspector.
#[async_trait]
pub trait AdbLocalNetworkEvidenceProviding: trail_base::Capabilities {
    async fn is_adb_local_network_blocked(&self) -> bool;
    /// True when Local Network is blocked and the adb server was not started by this Trail, so
    /// `restart_adb_server()` would help.
    async fn is_adb_server_restart_offered(&self) -> bool;
    fn adb_local_network_evidence_changes(&self) -> EventStream<()>;
    /// Restarts the adb server from this daemon (`kill-server` + `start-server`) with the person's
    /// consent, so the new server takes this daemon's Local Network access.
    async fn restart_adb_server(&self) -> TrailResult<()>;
}
