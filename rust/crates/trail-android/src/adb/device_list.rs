//! The long device list (`devices -l` / one `track-devices-l` payload).
//!
//! Format per line: `<serial> <state> [key:value …]`, where the state may span several words
//! (`no permissions (…); see […]`). Attribute keys are the ones adb prints.

use std::collections::BTreeMap;

const ATTRIBUTE_KEYS: [&str; 5] = ["usb", "product", "model", "device", "transport_id"];
const MDNS_SERVICE_SUFFIXES: [&str; 2] = ["._adb-tls-connect._tcp", "._adb._tcp"];

/// The adb server's state for one transport.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AdbConnectionState {
    Device,
    Offline,
    /// The device has not accepted this computer's key; it asks the user on its screen.
    Unauthorized,
    /// The key exchange is in progress (lasts milliseconds on a trusted host).
    Authorizing,
    Connecting,
    Bootloader,
    Recovery,
    Rescue,
    Sideload,
    Host,
    /// The host cannot open the USB device (`no permissions (…)`).
    NoPermissions(String),
    Other(String),
}

impl AdbConnectionState {
    fn from_raw(raw: &str) -> Self {
        match raw {
            "device" => Self::Device,
            "offline" => Self::Offline,
            "unauthorized" => Self::Unauthorized,
            "authorizing" => Self::Authorizing,
            "connecting" => Self::Connecting,
            "bootloader" => Self::Bootloader,
            "recovery" => Self::Recovery,
            "rescue" => Self::Rescue,
            "sideload" => Self::Sideload,
            "host" => Self::Host,
            _ if raw.starts_with("no permissions") => Self::NoPermissions(raw.to_owned()),
            _ => Self::Other(raw.to_owned()),
        }
    }
}

/// How the adb server reaches a transport, read from its serial and attributes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AdbTransportKind {
    /// `emulator-<console port>`: an Android Emulator, never a physical device.
    Emulator,
    Usb,
    /// adb over Wi‑Fi found by mDNS (`adb-<serial>-<id>._adb-tls-connect._tcp`).
    NetworkMdns,
    /// adb over the network by address (`host:port`), after `adb connect`.
    NetworkAddress,
    Unknown,
}

/// One row of the adb server's device list. `serial` is the adb transport name: an address or
/// mDNS instance for network transports, so it is never a device identity on its own.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AdbDeviceEntry {
    pub serial: String,
    pub state: AdbConnectionState,
    pub attributes: BTreeMap<String, String>,
}

impl AdbDeviceEntry {
    pub fn transport_id(&self) -> Option<&str> {
        self.attributes.get("transport_id").map(String::as_str)
    }

    /// The model, with the underscores adb prints in place of spaces turned back.
    pub fn model(&self) -> Option<String> {
        self.attributes.get("model").map(|model| model.replace('_', " "))
    }

    pub fn product(&self) -> Option<&str> {
        self.attributes.get("product").map(String::as_str)
    }

    pub fn transport_kind(&self) -> AdbTransportKind {
        if self.serial.strip_prefix("emulator-").is_some_and(|port| port.parse::<i64>().is_ok()) {
            return AdbTransportKind::Emulator;
        }
        if self.attributes.contains_key("usb") {
            return AdbTransportKind::Usb;
        }
        if MDNS_SERVICE_SUFFIXES.iter().any(|suffix| self.serial.ends_with(suffix)) {
            return AdbTransportKind::NetworkMdns;
        }
        match self.serial.rsplit_once(':') {
            Some((_, port)) if port.parse::<i64>().is_ok() => AdbTransportKind::NetworkAddress,
            // adb on Windows prints no `usb` attribute, so a cable is what no other transport is.
            // A state adb does not have means the line is not `<serial> <state>` to begin with.
            _ if matches!(self.state, AdbConnectionState::Other(_)) => AdbTransportKind::Unknown,
            _ => AdbTransportKind::Usb,
        }
    }
}

/// The device serial number in an mDNS instance name (`adb-<serial>-<id>`): what lies between
/// `adb-` and the last `-`. `None` when the name is not that shape.
pub fn mdns_serial_number(name: &str) -> Option<String> {
    let instance = name.split('.').find(|part| !part.is_empty())?;
    let (serial, _) = instance.strip_prefix("adb-")?.rsplit_once('-')?;
    (!serial.is_empty()).then(|| serial.to_owned())
}

pub fn parse_device_list(text: &str) -> Vec<AdbDeviceEntry> {
    text.split(['\n', '\r']).filter_map(parse_device_line).collect()
}

pub fn parse_device_line(line: &str) -> Option<AdbDeviceEntry> {
    let mut tokens: Vec<String> =
        line.split([' ', '\t']).filter(|token| !token.is_empty()).map(str::to_owned).collect();
    if tokens.len() < 2 || tokens[0] == "List" || tokens[0] == "*" {
        return None;
    }
    // An mDNS instance renamed after a name conflict has a space in it
    // (`adb-<serial>-<id> (2)._adb-tls-connect._tcp`): the serial runs up to the service type.
    if !tokens[0].contains("._adb")
        && let Some(end) =
            (1..tokens.len()).find(|&index| MDNS_SERVICE_SUFFIXES.iter().any(|suffix| tokens[index].ends_with(suffix)))
    {
        let serial = tokens[..=end].join(" ");
        tokens.splice(..=end, [serial]);
        if tokens.len() < 2 {
            return None;
        }
    }
    let mut state = Vec::new();
    let mut attributes = BTreeMap::new();
    for token in &tokens[1..] {
        match token.split_once(':') {
            Some((key, value)) if ATTRIBUTE_KEYS.contains(&key) => {
                attributes.insert(key.to_owned(), value.to_owned());
            }
            _ if attributes.is_empty() => state.push(token.as_str()),
            _ => {}
        }
    }
    if state.is_empty() {
        return None;
    }
    let state = AdbConnectionState::from_raw(&state.join(" "));
    Some(AdbDeviceEntry { serial: tokens.swap_remove(0), state, attributes })
}
