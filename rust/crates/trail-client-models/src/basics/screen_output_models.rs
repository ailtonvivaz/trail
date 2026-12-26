//! The screen's geometry, orientation and captures.

use serde::{Deserialize, Serialize};

use super::{ResponseMetadata, ScreenDisplay};

pub struct ScreenOutputLimits;

impl ScreenOutputLimits {
    pub const MAXIMUM_SCREENSHOT_BYTES: usize = 32 * 1_024 * 1_024;
}

crate::wire_enum! {
    ScreenOrientation {
        Portrait => "portrait",
        Landscape => "landscape",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    DevicePhysicalOrientation {
        Portrait => "portrait",
        PortraitUpsideDown => "portraitUpsideDown",
        LandscapeLeft => "landscapeLeft",
        LandscapeRight => "landscapeRight",
        FaceUp => "faceUp",
        FaceDown => "faceDown",
        Unknown => "unknown",
    }
}

/// One point in the screen's own coordinate space, in points. Carries `AXActivationPoint`: the point
/// UIKit itself would use to activate an element, which the center of its frame is not.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScreenPoint {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScreenRect {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScreenPixelSize {
    pub width: i64,
    pub height: i64,
}

/// The display's official rounded-corner radii in pixels of the upright viewport.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenCornerRadii {
    #[serde(serialize_with = "crate::numbers")]
    pub top_left: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub top_right: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub bottom_right: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub bottom_left: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenGeometry {
    pub viewport_in_screen_points: ScreenRect,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pixel_size: Option<ScreenPixelSize>,
    #[serde(serialize_with = "crate::numbers")]
    pub scale: f64,
    pub orientation: ScreenOrientation,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_physical_orientation: Option<DevicePhysicalOrientation>,
    /// Display identity, foldable posture and native-buffer rotation.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display: Option<ScreenDisplay>,
    /// The display's official corner radii in upright pixels; absent when unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub corner_radii: Option<ScreenCornerRadii>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenInfo {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub geometry: ScreenGeometry,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "capturedAtMonotonicNanoseconds")]
    pub captured_at_monotonic_nanoseconds: u64,
    pub metadata: ResponseMetadata,
}

/// A bounded PNG and its validated provenance. Not serialized: transport framing owns the binary
/// representation, while callers choose persistence.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenCapture {
    pub device_id: String,
    pub png: Vec<u8>,
    pub geometry: ScreenGeometry,
    pub sha256: String,
    pub session_id: String,
    pub generation: u64,
    pub captured_at_monotonic_nanoseconds: u64,
    pub metadata: ResponseMetadata,
}
