//! Pure mapping from presence and lockdown outcome to a `DeviceDescriptor`.

use std::collections::HashSet;
use std::sync::{LazyLock, Mutex};

use trail_base::{DeviceId, DeviceNamespace, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, DiagnosticField,
    PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};
use trail_ios_device_contracts::{IosDeviceModelName, IosDeviceSlowLinkTracker};
use trail_logging::{Area, LogValue, Logger};

use crate::device_registry::IosPresentDevice;
use crate::lockdown::IosLockdownValues;

static LOG: Logger = Logger::new(Area::Ios, "device-boot-identity");

/// What lockdown said about a present device, as the descriptor needs it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosLockdownOutcome {
    Values(IosLockdownValues),
    Untrusted,
    /// The device is locked; Trail never unlocks it and waits for the user.
    Locked,
    /// Lockdown could not be read for a reason that is not trust (timeout, device busy or locked
    /// during the handshake, usbmuxd race).
    Unreadable(String),
}

/// A physical device is never `Stopped`: it is `Started` when Trail can work with it, `Unavailable`
/// with a diagnostic when it needs something from the user, and `Unknown` with a diagnostic when
/// lockdown could not be read at all. The active transport is the one the live Session generation
/// rides on (`session_transport`) while it is present, else USB before the network.
///
/// The descriptor does not carry `ddi_missing`: reading the mounter costs a device round trip that
/// discovery must not pay on every tick. The Doctor's `developer_disk_image` check reports it.
pub struct IosDeviceDescriptorMapper;

impl IosDeviceDescriptorMapper {
    /// The lowest OS Trail lets a physical iPhone or iPad try. iOS 17 is where the user-space tunnel
    /// exists; 17 to 25 are untested and promised to nobody (unsupported): they are allowed in, and
    /// what works is whatever works. iOS 26 is the oldest one validated (HID and CMIO USB mirror).
    pub const MINIMUM_MAJOR_VERSION: i64 = 17;
    /// `SafeDiagnostic.code` for a lockdown read that failed for a reason other than trust.
    pub const LOCKDOWN_UNREADABLE_CODE: &'static str = "lockdown_unreadable";

    /// Developer Mode off, with the step that turns it on (the CLI and MCP show this text as is).
    pub fn developer_mode_disabled_diagnostic() -> SafeDiagnostic {
        PhysicalDeviceDiagnostic::DeveloperModeDisabled.diagnostic_with_message(
            "Developer Mode is turned off on the iPhone. Turn it on in Settings › Privacy & Security › Developer Mode, then restart the iPhone.",
            Vec::new(),
        )
    }

    pub fn descriptor(
        present: &IosPresentDevice,
        outcome: &IosLockdownOutcome,
        session_transport: Option<DeviceTransport>,
        slow_link: bool,
        wireless_turned_on: bool,
        observed_monotonic_nanoseconds: u64,
    ) -> TrailResult<DeviceDescriptor> {
        let device_id = DeviceId::new(DeviceNamespace::IosDevice, present.udid.clone())?;
        let mut name = present.udid.clone();
        let mut runtime = "iOS".to_owned();
        let mut hardware_model = "unknown".to_owned();
        let mut state = DeviceObservedState::Started;
        let mut diagnostic = None;
        let mut boot_session_id = None;

        match outcome {
            IosLockdownOutcome::Values(values) => {
                boot_session_id = non_empty(values.boot_session_id.as_deref());
                name = non_empty(values.device_name.as_deref())
                    .or_else(|| non_empty(values.product_type.as_deref()))
                    .unwrap_or(&present.udid)
                    .to_owned();
                let version = non_empty(values.product_version.as_deref());
                if let Some(version) = version {
                    runtime = format!("iOS {version}");
                }
                if let Some(product_type) = non_empty(values.product_type.as_deref()) {
                    hardware_model = product_type.to_owned();
                }
                match version.and_then(|version| major_version(version).map(|major| (version, major))) {
                    Some((version, major)) if major < Self::MINIMUM_MAJOR_VERSION => {
                        state = DeviceObservedState::Unavailable;
                        diagnostic = Some(PhysicalDeviceDiagnostic::OsVersionUnsupported.diagnostic_with_fields(vec![
                            DiagnosticField::new("productVersion", version),
                            DiagnosticField::new("minimumMajorVersion", Self::MINIMUM_MAJOR_VERSION.to_string()),
                        ]));
                    }
                    _ if values.developer_mode_enabled == Some(false) => {
                        state = DeviceObservedState::Unavailable;
                        diagnostic = Some(Self::developer_mode_disabled_diagnostic());
                    }
                    _ => {}
                }
            }
            IosLockdownOutcome::Untrusted => {
                state = DeviceObservedState::Unavailable;
                diagnostic = Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic());
            }
            IosLockdownOutcome::Locked => {
                state = DeviceObservedState::Unavailable;
                diagnostic = Some(PhysicalDeviceDiagnostic::RequiresUnlock.diagnostic());
            }
            IosLockdownOutcome::Unreadable(cause) => {
                state = DeviceObservedState::Unknown;
                diagnostic = Some(SafeDiagnostic::new(
                    Self::LOCKDOWN_UNREADABLE_CODE,
                    "The device could not be read.",
                    vec![DiagnosticField::new("cause", cause.clone())],
                ));
            }
        }

        // Timeouts in a row with the tunnel alive: the device stays started, the diagnostic says why
        // calls lag.
        if slow_link && state == DeviceObservedState::Started && diagnostic.is_none() {
            diagnostic = Some(IosDeviceSlowLinkTracker::diagnostic());
        }

        let known_model = hardware_model != "unknown";
        let connection = PhysicalDeviceConnection::new(
            present.transports.iter().copied(),
            session_transport
                .filter(|transport| present.transports.contains(transport))
                .unwrap_or_else(|| present.active_transport()),
            hardware_model.clone(),
            Self::wireless_set_up(present, outcome, wireless_turned_on),
            present.network_address.clone(),
        )?;
        let boot_identity =
            (state == DeviceObservedState::Started).then(|| Self::boot_identity(present, boot_session_id));
        let mut init = DeviceDescriptorInit::new(device_id, name, runtime, state, observed_monotonic_nanoseconds);
        init.model_name = if known_model { IosDeviceModelName::name(Some(hardware_model.as_str())) } else { None };
        init.hardware_model = known_model.then_some(hardware_model);
        init.manufacturer = Some("Apple".to_owned());
        init.boot_identity = boot_identity;
        init.diagnostic = diagnostic;
        init.physical_connection = Some(connection);
        DeviceDescriptor::new(init)
    }

    /// Whether the device's Wi-Fi connection is set up for this Mac: it reaches the Mac over the
    /// network already, Trail turned the switches on during this plug, or lockdown said both are on.
    /// `None` when lockdown could not be read.
    pub fn wireless_set_up(present: &IosPresentDevice, outcome: &IosLockdownOutcome, turned_on: bool) -> Option<bool> {
        if present.transports.contains(&DeviceTransport::Network) || turned_on {
            return Some(true);
        }
        match outcome {
            IosLockdownOutcome::Values(values) => values.wireless_set_up(),
            _ => None,
        }
    }

    /// What tells one boot of the device from the next: lockdown's `BootSessionID`, which changes on
    /// every reboot and only then. Without it (not read, or the device does not report it) the
    /// identity falls back to the usbmuxd attach generation: a reboot detaches and re-attaches the
    /// device, which moves it, but so does a replug, which only makes a tool re-apply what it set.
    pub fn boot_identity(present: &IosPresentDevice, boot_session_id: Option<&str>) -> String {
        static FALLBACK_LOGGED: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(Mutex::default);
        if let Some(id) = non_empty(boot_session_id) {
            return id.to_owned();
        }
        if crate::locked(&FALLBACK_LOGGED).insert(present.udid.clone()) {
            LOG.debug(
                "no BootSessionID; boot identity falls back to the usbmuxd attach generation",
                &[("device", LogValue::id(&present.udid))],
            );
        }
        format!("usbmuxd-attach-{}", present.attach_generation)
    }
}

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.filter(|value| !value.is_empty())
}

/// The number before the first dot.
pub(crate) fn major_version(version: &str) -> Option<i64> {
    version.split('.').find(|part| !part.is_empty())?.parse().ok()
}
