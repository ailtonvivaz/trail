//! Foldable devices and device orientation.

use serde::{Deserialize, Serialize};

use super::{DevicePhysicalOrientation, ResponseMetadata, ScreenPixelSize};

crate::wire_enum! {
    /// Which panel of a foldable device is lit (`folded` lights the cover).
    DevicePosture {
        Folded => "folded",
        Unfolded => "unfolded",
    }
}

/// Display a geometry was measured on. `panel_count > 1` marks a foldable. Viewport and pixels are
/// upright; `content_rotation` clockwise quarter turns bring `native_pixel_size` (the shape of raw
/// stream frames) upright.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenDisplay {
    pub identifier: i64,
    pub panel_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub posture: Option<DevicePosture>,
    pub native_pixel_size: ScreenPixelSize,
    pub content_rotation: i64,
}

impl ScreenDisplay {
    pub fn is_foldable(&self) -> bool {
        self.panel_count > 1
    }
}

crate::wire_enum! {
    /// A named physical pose of a foldable device: the shape of the fold, apart from how the device
    /// is held (its orientation). The daemon owns the presets (hinge angle, lit panel and, for `tent`
    /// and `laptop`, the orientation they are put down in) and reports which one the device rests in,
    /// however it is held.
    DevicePose {
        Closed => "closed",
        Tent => "tent",
        Laptop => "laptop",
        Book => "book",
        Open => "open",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceFoldState {
    pub posture: DevicePosture,
    /// Absent when the guest delivered no hinge sample.
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub hinge_angle_degrees: Option<f64>,
    pub display_identifier: i64,
    pub panel_count: i64,
    /// The physical device orientation: the one the Session set, else the one the platform reports
    /// for the lit panel; absent while unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orientation: Option<DevicePhysicalOrientation>,
    /// The named pose the device rests in, however it is held; absent between poses.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pose: Option<DevicePose>,
    /// The poses this device can hold, in [`DevicePose`] order (a Pixel Fold has no tent); a change
    /// to any other is refused. Clients offer only these.
    pub supported_poses: Vec<DevicePose>,
}

/// Where an explicit fold change moves the hinge: a posture (folded 0°, unfolded 180°), a named pose
/// (its hinge angle, and the orientation of `tent` and `laptop`), both waiting for their panel to
/// light, or any angle in `0...180`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DeviceFoldTarget {
    Posture(DevicePosture),
    Pose(DevicePose),
    Angle(f64),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceFoldResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: DeviceFoldState,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceFoldChangeResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub before: DeviceFoldState,
    /// A posture or pose target lit its panel; one that does not light fails `timeout` instead.
    pub after: DeviceFoldState,
    #[serde(rename = "durationMilliseconds")]
    pub duration_milliseconds: i64,
    pub metadata: ResponseMetadata,
}

/// A turn the device took (`change_device_orientation`): the Session mutation that carried it. The
/// guest redraws for it and the screen geometry reports it a moment later.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceOrientationChangeResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub orientation: DevicePhysicalOrientation,
    #[serde(rename = "durationMilliseconds")]
    pub duration_milliseconds: i64,
    pub metadata: ResponseMetadata,
}
