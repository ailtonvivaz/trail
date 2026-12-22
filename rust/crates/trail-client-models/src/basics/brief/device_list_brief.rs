use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceEnvironment, DevicePlatform};

use crate::basics::{
    DeviceDescriptor, DeviceDisplayState, DeviceList, DeviceLockState, DeviceObservedState,
    DeviceRestartReceipt, DeviceStartReceipt, DeviceStopReceipt, DeviceTransport, DeviceUsageState,
    HostPlatformSetup, SafeDiagnostic, ScreenReaderKind,
};

crate::wire_enum! {
    /// Whether the device is on, in one word (`DeviceDescriptor::observed_state`).
    DeviceBriefState {
        On => "on",
        Off => "off",
        Transitioning => "transitioning",
        Unavailable => "unavailable",
        Unknown => "unknown",
    }
}

impl From<DeviceObservedState> for DeviceBriefState {
    fn from(state: DeviceObservedState) -> Self {
        match state {
            DeviceObservedState::Started => Self::On,
            DeviceObservedState::Stopped => Self::Off,
            DeviceObservedState::Transitioning => Self::Transitioning,
            DeviceObservedState::Unavailable => Self::Unavailable,
            DeviceObservedState::Unknown => Self::Unknown,
        }
    }
}

crate::wire_enum! {
    /// Who uses the device. The owner of a device another Trail holds stays in the full result.
    DeviceBriefUse {
        Free => "free",
        ThisTrail => "thisTrail",
        OtherTrail => "otherTrail",
    }
}

crate::wire_enum! {
    /// How a physical device is reached (`DeviceTransport::Network` is Wi-Fi).
    DeviceBriefTransport {
        Usb => "usb",
        Wifi => "wifi",
    }
}

impl From<DeviceTransport> for DeviceBriefTransport {
    fn from(transport: DeviceTransport) -> Self {
        match transport {
            DeviceTransport::Usb => Self::Usb,
            DeviceTransport::Network => Self::Wifi,
        }
    }
}

/// One device in the brief list. `ref` and `name` are accepted as `deviceId`. Not in it: the
/// canonical id, `bootIdentity`, runtime, executables, pids and counters.
///
/// Only when they exist: `model` (the commercial model, else the hardware identifier; left out when
/// it is the name, as an Android device is named by its model), `lock` (the lock screen holds the
/// Session back; not part of the descriptor, so the caller reads it and passes it in), `transport`
/// (physical devices) and `screenReader` (on).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceBrief {
    #[serde(rename = "ref")]
    pub reference: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub platform: DevicePlatform,
    pub environment: DeviceEnvironment,
    pub state: DeviceBriefState,
    #[serde(rename = "use")]
    pub usage: DeviceBriefUse,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lock: Option<DeviceLockState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transport: Option<DeviceBriefTransport>,
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
    pub screen_reader: Option<ScreenReaderKind>,
}

impl DeviceBrief {
    /// `lock` is kept only when the device is locked or unlocking; an unlocked device has none.
    pub fn new(device: &DeviceDescriptor, lock: Option<DeviceLockState>) -> Self {
        let usage = if device.holder.is_some()
            || device.display_state == Some(DeviceDisplayState::InUseByOtherTrail)
        {
            DeviceBriefUse::OtherTrail
        } else if device
            .usage
            .as_ref()
            .is_some_and(|usage| usage.state != DeviceUsageState::Free)
        {
            DeviceBriefUse::ThisTrail
        } else {
            DeviceBriefUse::Free
        };
        Self {
            reference: device.reference.clone(),
            name: device.name.clone(),
            model: device
                .shown_model()
                .filter(|model| *model != device.name)
                .map(str::to_owned),
            platform: device.platform,
            environment: device.environment,
            state: device.observed_state.into(),
            usage,
            lock: lock.filter(|lock| *lock != DeviceLockState::Unlocked),
            transport: device
                .physical_connection
                .as_ref()
                .map(|connection| connection.active_transport.into()),
            screen_reader: device
                .screen_reader
                .as_ref()
                .filter(|reader| reader.enabled)
                .map(|reader| reader.reader),
        }
    }
}

/// The brief form of the device list. `notConfigured` and `diagnostics` only when not empty.
/// `configurationRequired` of the full list is left out: it is true exactly when every adapter is in
/// `notConfigured`, which the brief already carries.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceListBrief {
    pub devices: Vec<DeviceBrief>,
    #[serde(rename = "notConfigured", skip_serializing_if = "Option::is_none")]
    pub not_configured: Option<Vec<HostPlatformSetup>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostics: Option<Vec<SafeDiagnostic>>,
}

impl DeviceListBrief {
    /// `locks` holds the lock state a caller read per canonical `deviceID`.
    pub fn new(list: &DeviceList, locks: &BTreeMap<String, DeviceLockState>) -> Self {
        Self {
            devices: list
                .devices
                .iter()
                .map(|device| DeviceBrief::new(device, locks.get(&device.device_id).copied()))
                .collect(),
            not_configured: (!list.not_configured.is_empty()).then(|| list.not_configured.clone()),
            diagnostics: (!list.diagnostics.is_empty()).then(|| list.diagnostics.clone()),
        }
    }
}

/// The brief form of a device power operation (start, stop, restart): `{"device":…,"state":"on"}`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DevicePowerBrief {
    pub device: String,
    pub state: DeviceBriefState,
}

impl From<&DeviceDescriptor> for DevicePowerBrief {
    fn from(descriptor: &DeviceDescriptor) -> Self {
        Self {
            device: descriptor.reference.clone(),
            state: descriptor.observed_state.into(),
        }
    }
}

impl From<&DeviceStartReceipt> for DevicePowerBrief {
    fn from(receipt: &DeviceStartReceipt) -> Self {
        Self::from(&receipt.device)
    }
}

impl From<&DeviceStopReceipt> for DevicePowerBrief {
    fn from(receipt: &DeviceStopReceipt) -> Self {
        Self::from(&receipt.device)
    }
}

impl From<&DeviceRestartReceipt> for DevicePowerBrief {
    fn from(receipt: &DeviceRestartReceipt) -> Self {
        Self::from(&receipt.device)
    }
}
