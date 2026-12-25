use async_trait::async_trait;
use serde::Deserialize;
use trail_device::DeviceTransport;

/// What discovery needs from lockdown's `GetValue`, read over a TLS session with the pairing record.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct IosLockdownValues {
    pub device_name: Option<String>,
    /// The hardware model, e.g. `iPhone18,1`.
    pub product_type: Option<String>,
    /// The OS version, e.g. `27.0.1`.
    pub product_version: Option<String>,
    /// Whether a passcode is set. Says nothing about whether the device is locked right now.
    pub password_protected: Option<bool>,
    /// `None` when the device does not report it (before iOS 16, or the read failed).
    pub developer_mode_enabled: Option<bool>,
    /// Changes on every reboot of the device; `None` when the device does not report it.
    pub boot_session_id: Option<String>,
    /// The device's language (`com.apple.international`), e.g. `pt-BR`; `None` when not reported.
    pub language: Option<String>,
    /// The device's region (`com.apple.international`), e.g. `pt_BR`; `None` when not reported.
    pub locale: Option<String>,
    /// `EnableWifiConnections` (`com.apple.mobile.wireless_lockdown`), read only; `None` when not
    /// reported.
    pub wifi_connections_enabled: Option<bool>,
    /// `EnableWifiDebugging` (Xcode's "Connect via network"), read only; `None` when not reported.
    pub wifi_debugging_enabled: Option<bool>,
}

impl IosLockdownValues {
    /// Whether the Wi-Fi connection is set up for this Mac: both switches on. `false` when one is
    /// reported off; `None` when neither says off and one is not reported.
    pub fn wireless_set_up(&self) -> Option<bool> {
        match (self.wifi_connections_enabled, self.wifi_debugging_enabled) {
            (Some(true), Some(true)) => Some(true),
            (Some(false), _) | (_, Some(false)) => Some(false),
            _ => None,
        }
    }
}

/// Why lockdown could not be read.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosLockdownFailure {
    /// No pairing record, or the device refused the pairing or the session (not trusted, or the
    /// trust dialog is still open).
    Untrusted(String),
    /// The device is locked: lockdown refuses the session until the user unlocks it.
    Locked(String),
    /// usbmuxd no longer lists the device.
    NotFound(String),
    Other(String),
}

impl IosLockdownFailure {
    pub fn message(&self) -> &str {
        match self {
            Self::Untrusted(message) | Self::Locked(message) | Self::NotFound(message) | Self::Other(message) => {
                message
            }
        }
    }
}

impl std::fmt::Display for IosLockdownFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for IosLockdownFailure {}

/// Reads lockdown values for one device. The implementation backed by the device library lives
/// with that library.
#[async_trait]
pub trait IosLockdownReading: Send + Sync {
    async fn read_values(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosLockdownValues, IosLockdownFailure>;
}

/// What the device says about its Wi-Fi switches (lockdown domain
/// `com.apple.mobile.wireless_lockdown`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosWirelessState {
    /// `EnableWifiConnections` (Finder's "Show this iPhone when on Wi-Fi"); `None` when not
    /// reported.
    pub connections_enabled: Option<bool>,
}

/// Reads the device's Wi-Fi switches without changing them.
#[async_trait]
pub trait IosWirelessStateReading: Send + Sync {
    async fn read_wireless_state(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosWirelessState, IosLockdownFailure>;
}

/// What turning the device's Wi-Fi switches on for this Mac did.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosWirelessSwitches {
    /// The switches found off and turned on now; empty when both were already on.
    pub enabled: Vec<String>,
}

/// Turns on, for this Mac, the switches that let it reach the device over Wi-Fi once the cable is
/// gone (lockdown domain `com.apple.mobile.wireless_lockdown`: `EnableWifiConnections`, Finder's
/// "Show this iPhone when on Wi-Fi"; `EnableWifiDebugging`, Xcode's "Connect via network"). A switch
/// already on is left alone.
#[async_trait]
pub trait IosWirelessEnabling: Send + Sync {
    async fn enable_wireless(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosWirelessSwitches, IosLockdownFailure>;
}

/// What the device's `mobile_image_mounter` says, read only.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDdiStatus {
    /// Whether a developer disk image is mounted.
    pub mounted: bool,
    /// `None` when the device did not answer the question.
    pub developer_mode_enabled: Option<bool>,
}

/// Reads the developer disk image status of one device. Never mounts.
#[async_trait]
pub trait IosDdiStatusReading: Send + Sync {
    async fn read_status(&self, udid: &str, transport: DeviceTransport) -> Result<IosDdiStatus, IosLockdownFailure>;
}

#[derive(Deserialize)]
struct Failure {
    kind: String,
    message: String,
}

fn failure(error: Option<Failure>, missing: &str) -> IosLockdownFailure {
    let Some(Failure { kind, message }) = error else { return IosLockdownFailure::Other(missing.to_owned()) };
    match kind.as_str() {
        "untrusted" => IosLockdownFailure::Untrusted(message),
        "locked" => IosLockdownFailure::Locked(message),
        "not_found" => IosLockdownFailure::NotFound(message),
        _ => IosLockdownFailure::Other(message),
    }
}

fn envelope<'a, T: Deserialize<'a>>(data: &'a [u8], not_understood: &str) -> Result<T, IosLockdownFailure> {
    serde_json::from_slice(data).map_err(|_| IosLockdownFailure::Other(not_understood.to_owned()))
}

/// A single request to Diagnostics Relay. Acceptance does not establish that the device has returned.
#[async_trait]
pub trait IosDeviceRestarting: Send + Sync {
    async fn restart(&self, udid: &str, transport: DeviceTransport) -> Result<(), IosLockdownFailure>;
}

pub struct IosRestartJson;

impl IosRestartJson {
    pub fn decode(data: &[u8]) -> Result<(), IosLockdownFailure> {
        #[derive(Deserialize)]
        struct Envelope {
            ok: bool,
            error: Option<Failure>,
        }
        let reply: Envelope = envelope(data, "The restart reply was not understood.")?;
        if reply.ok && reply.error.is_none() {
            Ok(())
        } else {
            Err(failure(reply.error, "The device did not accept the restart."))
        }
    }
}

/// The JSON the device library returns for the lockdown values.
pub struct IosLockdownJson;

impl IosLockdownJson {
    pub fn decode(data: &[u8]) -> Result<IosLockdownValues, IosLockdownFailure> {
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct Values {
            device_name: Option<String>,
            product_type: Option<String>,
            product_version: Option<String>,
            password_protected: Option<bool>,
            developer_mode_status: Option<bool>,
            #[serde(rename = "BootSessionID")]
            boot_session_id: Option<String>,
            language: Option<String>,
            locale: Option<String>,
            enable_wifi_connections: Option<bool>,
            enable_wifi_debugging: Option<bool>,
        }
        #[derive(Deserialize)]
        struct Envelope {
            ok: bool,
            values: Option<Values>,
            error: Option<Failure>,
        }

        let envelope: Envelope = envelope(data, "The lockdown reply was not understood.")?;
        match envelope.values {
            Some(values) if envelope.ok => Ok(IosLockdownValues {
                device_name: values.device_name,
                product_type: values.product_type,
                product_version: values.product_version,
                password_protected: values.password_protected,
                developer_mode_enabled: values.developer_mode_status,
                boot_session_id: values.boot_session_id,
                language: values.language,
                locale: values.locale,
                wifi_connections_enabled: values.enable_wifi_connections,
                wifi_debugging_enabled: values.enable_wifi_debugging,
            }),
            _ => Err(failure(envelope.error, "The lockdown reply carried no values.")),
        }
    }
}

/// The JSON of the device library's Wi-Fi switch call.
pub struct IosWirelessSwitchesJson;

impl IosWirelessSwitchesJson {
    pub fn decode(data: &[u8]) -> Result<IosWirelessSwitches, IosLockdownFailure> {
        #[derive(Deserialize)]
        struct Values {
            enabled: Vec<String>,
        }
        #[derive(Deserialize)]
        struct Envelope {
            ok: bool,
            values: Option<Values>,
            error: Option<Failure>,
        }

        let envelope: Envelope = envelope(data, "The lockdown Wi-Fi reply was not understood.")?;
        match envelope.values {
            Some(values) if envelope.ok => Ok(IosWirelessSwitches { enabled: values.enabled }),
            _ => Err(failure(envelope.error, "The lockdown Wi-Fi reply carried no values.")),
        }
    }
}

/// The JSON of the device library's developer disk image status.
pub struct IosDdiStatusJson;

impl IosDdiStatusJson {
    pub fn decode(data: &[u8]) -> Result<IosDdiStatus, IosLockdownFailure> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Envelope {
            ok: bool,
            mounted: Option<bool>,
            developer_mode: Option<bool>,
            error: Option<Failure>,
        }

        let envelope: Envelope = envelope(data, "The developer disk image reply was not understood.")?;
        match envelope.mounted {
            Some(mounted) if envelope.ok => {
                Ok(IosDdiStatus { mounted, developer_mode_enabled: envelope.developer_mode })
            }
            _ => Err(failure(envelope.error, "The developer disk image reply carried no status.")),
        }
    }
}
