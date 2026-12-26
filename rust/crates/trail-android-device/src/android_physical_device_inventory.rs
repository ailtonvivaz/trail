//! What a physical device says about itself, its routes, and how the adb server's transports group
//! into devices.

use std::collections::{BTreeMap, HashMap};

use trail_android::adb::{
    AdbConnectionState, AdbDeviceEntry, AdbServerClient, AdbServerError, AdbTransportKind, mdns_serial_number,
};
use trail_base::{DeviceId, DeviceNamespace};
use trail_device::{
    DeviceTransport, DiagnosticField, PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};

/// What the device itself says about one adb transport, read with `getprop` once the transport is
/// usable. `ro.serialno` is the identity; the adb serial of a network transport is an address.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct AndroidDeviceIdentity {
    pub serial_number: String,
    pub manufacturer: String,
    pub model: String,
    /// `ro.product.marketname` (else `ro.product.vendor.marketname`): the commercial name some
    /// vendors set apart from a coded `ro.product.model`; `None` when the device does not set one.
    pub market_name: Option<String>,
    pub release_version: String,
    pub sdk_level: Option<i64>,
    /// `ro.kernel.qemu` / `ro.boot.qemu`: an emulator reached over TCP (`adb connect`, Genymotion)
    /// looks like a network device to adb; it is never a physical device.
    pub is_emulator: bool,
    /// `/proc/sys/kernel/random/boot_id`: changes on every boot, so a Session's generation is
    /// tied to one boot (a reboot drops the adb transport, which reads it again).
    pub boot_id: Option<String>,
}

/// One way the host reaches a physical device right now.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidPhysicalRoute {
    /// The adb transport name to pass as `-s` / `host:transport:`. Changes on every reconnect for
    /// network transports; never shown as identity.
    pub adb_serial: String,
    pub transport: DeviceTransport,
    pub state: AdbConnectionState,
    pub transport_id: Option<String>,
}

/// Every route of one physical Android device, grouped by `ro.serialno`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidPhysicalDeviceObservation {
    pub device_id: DeviceId,
    pub serial_number: String,
    /// USB first, then network, each ordered by adb serial.
    pub routes: Vec<AndroidPhysicalRoute>,
    /// From the device when a route is usable, else adb's `model:` attribute, else `None`.
    pub model: Option<String>,
    pub identity: Option<AndroidDeviceIdentity>,
}

impl AndroidPhysicalDeviceObservation {
    /// The route Trail uses: the first usable one (USB preferred, it is faster and never asks the
    /// network). `None` while no route is usable.
    pub fn active_route(&self) -> Option<&AndroidPhysicalRoute> {
        self.routes.iter().find(|route| route.state == AdbConnectionState::Device)
    }

    pub fn connection(&self) -> Option<PhysicalDeviceConnection> {
        let active = self.active_route()?;
        PhysicalDeviceConnection::new(
            self.routes.iter().map(|route| route.transport),
            active.transport,
            self.model.clone().unwrap_or_else(|| self.serial_number.clone()),
            Some(self.routes.iter().any(|route| route.transport == DeviceTransport::Network)),
            None,
        )
        .ok()
    }

    /// Why the device cannot be used, or `None` when a route is usable.
    pub fn diagnostic(&self) -> Option<SafeDiagnostic> {
        if self.active_route().is_some() {
            return None;
        }
        let states: Vec<&str> = self.routes.iter().map(|route| describe(&route.state)).collect();
        let fields = vec![DiagnosticField::new("adbState", states.join(","))];
        let any = |matches: fn(&AdbConnectionState) -> bool| self.routes.iter().any(|route| matches(&route.state));
        Some(if any(|state| matches!(state, AdbConnectionState::Unauthorized | AdbConnectionState::Authorizing)) {
            PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic_with_message(
                "Unlock the phone and allow USB debugging: check \"Always allow from this computer\", then tap Allow.",
                fields,
            )
        } else if any(|state| matches!(state, AdbConnectionState::NoPermissions(_))) {
            PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic_with_message(
                "The adb server has no permission to use this USB device. Unplug and plug the phone again; \
                 if it persists, restart the adb server.",
                fields,
            )
        } else {
            PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic_with_message(
                "The phone is not answering over adb. Check the cable or the Wi-Fi network; Trail reconnects on its own.",
                fields,
            )
        })
    }
}

pub(crate) fn describe(state: &AdbConnectionState) -> &'static str {
    match state {
        AdbConnectionState::Device => "device",
        AdbConnectionState::Offline => "offline",
        AdbConnectionState::Unauthorized => "unauthorized",
        AdbConnectionState::Authorizing => "authorizing",
        AdbConnectionState::Connecting => "connecting",
        AdbConnectionState::Bootloader => "bootloader",
        AdbConnectionState::Recovery => "recovery",
        AdbConnectionState::Rescue => "rescue",
        AdbConnectionState::Sideload => "sideload",
        AdbConnectionState::Host => "host",
        AdbConnectionState::NoPermissions(_) => "no_permissions",
        AdbConnectionState::Other(_) => "other",
    }
}

/// Groups the adb server's transports into physical devices. Pure: the caller supplies the
/// identities it has read from usable transports.
///
/// Identity of a transport, most to least authoritative:
/// 1. `ro.serialno` read from it (only possible in state `device`).
/// 2. USB: the adb serial, which adbd publishes from `ro.serialno` as the USB serial string.
/// 3. mDNS: the serial embedded in the instance name `adb-<serial>-<suffix>`.
///
/// A network address transport that cannot be read yet has no identity and is left out until it
/// becomes usable. Emulators are never physical devices.
pub struct AndroidPhysicalDeviceInventory;

impl AndroidPhysicalDeviceInventory {
    pub fn observe(
        entries: &[AdbDeviceEntry],
        identities: &HashMap<String, AndroidDeviceIdentity>,
    ) -> Vec<AndroidPhysicalDeviceObservation> {
        #[derive(Default)]
        struct Grouped {
            routes: Vec<AndroidPhysicalRoute>,
            adb_model: Option<String>,
            identity: Option<AndroidDeviceIdentity>,
        }
        let mut by_serial: BTreeMap<String, Grouped> = BTreeMap::new();
        for entry in entries {
            let transport = match entry.transport_kind() {
                AdbTransportKind::Emulator | AdbTransportKind::Unknown => continue,
                AdbTransportKind::Usb => DeviceTransport::Usb,
                AdbTransportKind::NetworkMdns | AdbTransportKind::NetworkAddress => DeviceTransport::Network,
            };
            let identity = (entry.state == AdbConnectionState::Device).then(|| identities.get(&entry.serial)).flatten();
            if identity.is_some_and(|identity| identity.is_emulator) {
                continue;
            }
            let Some(serial_number) =
                identity.map(|identity| identity.serial_number.clone()).or_else(|| Self::inferred_serial_number(entry))
            else {
                continue;
            };
            let grouped = by_serial.entry(serial_number).or_default();
            grouped.routes.push(AndroidPhysicalRoute {
                adb_serial: entry.serial.clone(),
                transport,
                state: entry.state.clone(),
                transport_id: entry.transport_id().map(str::to_owned),
            });
            if let Some(identity) = identity {
                grouped.identity = Some(identity.clone());
            }
            if let Some(model) = entry.model() {
                grouped.adb_model = Some(model);
            }
        }

        let mut devices: Vec<AndroidPhysicalDeviceObservation> = by_serial
            .into_iter()
            .filter_map(|(serial_number, mut grouped)| {
                let device_id = DeviceId::new(DeviceNamespace::AndroidDevice, &serial_number).ok()?;
                grouped.routes.sort_by(|a, b| (a.transport, &a.adb_serial).cmp(&(b.transport, &b.adb_serial)));
                let model = grouped
                    .identity
                    .as_ref()
                    .map(|identity| identity.model.clone())
                    .filter(|model| !model.is_empty())
                    .or(grouped.adb_model);
                Some(AndroidPhysicalDeviceObservation {
                    device_id,
                    serial_number,
                    routes: grouped.routes,
                    model,
                    identity: grouped.identity,
                })
            })
            .collect();
        devices.sort_by(|a, b| a.device_id.as_str().cmp(b.device_id.as_str()));
        devices
    }

    pub(crate) fn inferred_serial_number(entry: &AdbDeviceEntry) -> Option<String> {
        match entry.transport_kind() {
            AdbTransportKind::Usb => Some(entry.serial.clone()),
            // adb-<serial>-<suffix>._adb-tls-connect._tcp
            AdbTransportKind::NetworkMdns => mdns_serial_number(&entry.serial),
            AdbTransportKind::NetworkAddress | AdbTransportKind::Emulator | AdbTransportKind::Unknown => None,
        }
    }
}

/// Reads the identity of a usable transport through the adb server (one `getprop` round trip).
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidDeviceIdentityReader {
    client: AdbServerClient,
}

impl AndroidDeviceIdentityReader {
    pub fn new(client: AdbServerClient) -> Self {
        Self { client }
    }

    pub async fn read(&self, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError> {
        const KEYS: [&str; 9] = [
            "ro.serialno",
            "ro.product.manufacturer",
            "ro.product.model",
            "ro.build.version.release",
            "ro.build.version.sdk",
            "ro.kernel.qemu",
            "ro.boot.qemu",
            "ro.product.marketname",
            "ro.product.vendor.marketname",
        ];
        // One shell, one line per property, in order; empty lines keep their slot.
        let command = KEYS.map(|key| format!("getprop {key}")).join(";") + ";cat /proc/sys/kernel/random/boot_id";
        let output = self.client.shell(adb_serial, &command).await?;
        parse_identity(&String::from_utf8_lossy(&output), KEYS.len())
    }
}

fn parse_identity(output: &str, key_count: usize) -> Result<AndroidDeviceIdentity, AdbServerError> {
    let output = output.replace('\r', "");
    let values: Vec<&str> = output.split('\n').map(str::trim).collect();
    if values.len() < key_count + 1 || values[0].is_empty() {
        return Err(AdbServerError::ProtocolViolation { detail: "getprop returned no serial number".to_owned() });
    }
    let non_empty = |value: &str| (!value.is_empty()).then(|| value.to_owned());
    Ok(AndroidDeviceIdentity {
        serial_number: values[0].to_owned(),
        manufacturer: values[1].to_owned(),
        model: values[2].to_owned(),
        market_name: non_empty(values[7]).or_else(|| non_empty(values[8])),
        release_version: values[3].to_owned(),
        sdk_level: values[4].parse().ok(),
        is_emulator: values[5] == "1" || values[6] == "1",
        boot_id: non_empty(values[key_count]),
    })
}
