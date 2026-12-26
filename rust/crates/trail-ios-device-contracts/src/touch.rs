//! One finger (or several) on the iPhone's main touchscreen and on Indigo's digitizer.

use trail_runtime::{NormalizedPoint, ScreenEdges};

/// One edge of the single finger on the iPhone's main touchscreen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum IosDeviceTouchPhase {
    Down = 0,
    Move = 1,
    Up = 2,
    /// Releases the contact at its last sent point.
    Cancel = 3,
}

/// One contact in a multi-touch HID frame (report 0x09, up to 5 contacts in 0...65535 portrait panel
/// units).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceTouchContact {
    pub id: u8,
    pub touching: bool,
    pub point: IosDevicePanelPoint,
}

/// One sample of a contact on Indigo's digitizer. There is no cancel: a contact is released with
/// `End` at its last point.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum IosDeviceDigitizerPhase {
    Start = 0,
    Move = 1,
    End = 2,
}

/// The screen edge an Indigo digitizer contact is marked with (one per contact, unlike the
/// Simulator's bit mask). With an edge the contact is a system edge gesture (from the bottom: Home,
/// or held, the App Switcher; from the top: Notification Center on the left, Control Center on the
/// right); without one it is a plain touch. Seen on iOS 27.3: the flag makes the gesture, not the
/// position.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum IosDeviceScreenEdge {
    None = 0,
    Top = 1,
    Left = 2,
    Bottom = 3,
    Right = 4,
}

impl IosDeviceScreenEdge {
    /// The one edge Indigo is told about for a contact starting on `edges`: in a corner, bottom,
    /// then top, then the sides (the system gestures live on the bottom and the top).
    pub fn new(edges: ScreenEdges) -> Self {
        if edges.contains(ScreenEdges::BOTTOM) {
            Self::Bottom
        } else if edges.contains(ScreenEdges::TOP) {
            Self::Top
        } else if edges.contains(ScreenEdges::LEFT) {
            Self::Left
        } else if edges.contains(ScreenEdges::RIGHT) {
            Self::Right
        } else {
            Self::None
        }
    }
}

/// A point of the touchscreen in the HID panel units, 0...65535 on each axis, in the portrait panel
/// space (the panel's own orientation, not the UI's).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDevicePanelPoint {
    pub x: u16,
    pub y: u16,
}

impl IosDevicePanelPoint {
    pub const MAXIMUM: u16 = u16::MAX;

    pub const fn new(x: u16, y: u16) -> Self {
        Self { x, y }
    }

    /// The panel point of an upright normalized one, assuming the UI is in portrait (identity).
    pub fn normalized(point: NormalizedPoint) -> Self {
        let unit = |value: f64| (value.clamp(0.0, 1.0) * f64::from(Self::MAXIMUM)).round() as u16;
        Self { x: unit(point.x), y: unit(point.y) }
    }
}

/// Why a touch send did not succeed.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceInputFailure {
    /// The HID service link dropped while the tunnel is alive (or the library did not prove the
    /// tunnel either way): the report was not delivered. The Session goes on.
    Unavailable(String),
    /// The generation's tunnel is gone (the library's `tunnel: "lost"`, or a closed generation): the
    /// Session is retired.
    TunnelLost(String),
    /// No acknowledgement in time: the report may have been written, the outcome is unknown.
    Timeout(String),
    /// Refused locally before any write (a move without a finger down, an unknown phase): nothing was
    /// sent.
    Rejected(String),
    Other(String),
}

impl IosDeviceInputFailure {
    pub fn message(&self) -> &str {
        match self {
            Self::Unavailable(message)
            | Self::TunnelLost(message)
            | Self::Timeout(message)
            | Self::Rejected(message)
            | Self::Other(message) => message,
        }
    }
}

impl std::fmt::Display for IosDeviceInputFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for IosDeviceInputFailure {}
