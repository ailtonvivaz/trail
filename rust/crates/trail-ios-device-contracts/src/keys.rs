//! Buttons, key edges and orientation requests.

use trail_runtime::{DevicePhysicalOrientation, HardwareButton};

/// One edge of a button or key sent through Indigo.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum IosDeviceInputEdge {
    Down = 0,
    Up = 1,
    Cancel = 2,
}

/// A button as Indigo addresses it: HID usage page and usage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceButtonUsage {
    pub page: u16,
    pub usage: u16,
}

impl IosDeviceButtonUsage {
    // Consumer page usages confirmed on iOS 27.
    pub const HOME: Self = Self::new(0x0C, 0x40);
    pub const LOCK: Self = Self::new(0x0C, 0x30);
    pub const VOLUME_UP: Self = Self::new(0x0C, 0xE9);
    pub const VOLUME_DOWN: Self = Self::new(0x0C, 0xEA);
    /// The Action button (Telephony page).
    pub const ACTION: Self = Self::new(0x0B, 0x2D);

    pub const fn new(page: u16, usage: u16) -> Self {
        Self { page, usage }
    }

    /// The usage of a Trail hardware button, or `None` when Indigo has none for it (Camera Control).
    pub fn from_button(button: HardwareButton) -> Option<Self> {
        match button {
            HardwareButton::VolumeUp => Some(Self::VOLUME_UP),
            HardwareButton::VolumeDown => Some(Self::VOLUME_DOWN),
            HardwareButton::Power => Some(Self::LOCK),
            HardwareButton::Action => Some(Self::ACTION),
            HardwareButton::CameraControl => None,
        }
    }
}

/// What the device control service answers: the orientation now and the last upright or landscape
/// one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceOrientationState {
    pub orientation: DevicePhysicalOrientation,
    /// The last orientation that was not flat: what the UI follows while the device lies face up.
    pub non_flat_orientation: DevicePhysicalOrientation,
    /// The user's rotation lock (Control Center).
    pub locked: bool,
}

/// Reads the orientation, turns the device 90 degrees, or sets it to a held orientation in one
/// request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum IosDeviceOrientationRequest {
    Read = 0,
    /// Counter-clockwise.
    TurnLeft = 1,
    /// Clockwise.
    TurnRight = 2,
    /// To that held orientation (`devicectl device orientation set`), whatever the device has now.
    SetPortrait = 3,
    SetPortraitUpsideDown = 4,
    SetLandscapeLeft = 5,
    SetLandscapeRight = 6,
}

impl IosDeviceOrientationRequest {
    /// The request that sets `orientation`; `None` for a flat or unknown one (the device is never set
    /// face up or down).
    pub fn setting(orientation: DevicePhysicalOrientation) -> Option<Self> {
        match orientation {
            DevicePhysicalOrientation::Portrait => Some(Self::SetPortrait),
            DevicePhysicalOrientation::PortraitUpsideDown => Some(Self::SetPortraitUpsideDown),
            DevicePhysicalOrientation::LandscapeLeft => Some(Self::SetLandscapeLeft),
            DevicePhysicalOrientation::LandscapeRight => Some(Self::SetLandscapeRight),
            DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => None,
        }
    }
}
