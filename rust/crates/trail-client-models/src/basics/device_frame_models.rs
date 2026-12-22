//! Physical device artwork resolved by the daemon.
//!
//! The value is fully materialized: product layers receive bytes and geometry only, never a host
//! path, a daemon URL, or a platform-specific frame source.

use serde::{Deserialize, Serialize};

use super::{HardwareButton, ResponseMetadata, ScreenGeometry, ScreenPixelSize, ScreenRect};

/// A hardware button drawn on the frame: where a person presses it, in frame pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameButton {
    pub button: HardwareButton,
    pub rect: ScreenRect,
    /// The cap, drawn apart from the shell; absent when it is baked into the shell.
    pub artwork: Option<DeviceFrameButtonArtwork>,
}

/// A small PNG carried inline with the frame.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameInlineImage {
    pub pixel_size: ScreenPixelSize,
    pub png: Vec<u8>,
}

/// A button's cap: it rests at `rest_rect` and slides to `revealed_rect` under the pointer;
/// `pressed_image` replaces `image` while held. A cap behind the case shows only where `well` is
/// opaque. Rects are in frame pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameButtonArtwork {
    pub rest_rect: ScreenRect,
    pub revealed_rect: ScreenRect,
    pub image: DeviceFrameInlineImage,
    pub pressed_image: Option<DeviceFrameInlineImage>,
    pub well: Option<DeviceFrameButtonWell>,
}

/// Where a cap behind the case may show: `image` is opaque where the case is fully transparent, over
/// `rect` (frame pixels).
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameButtonWell {
    pub rect: ScreenRect,
    pub image: DeviceFrameInlineImage,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrame {
    pub device_id: String,
    /// The live Session behind a rotated frame; absent for the Session-less portrait shell of a
    /// stopped, booting or not-yet-ready device.
    pub session_id: Option<String>,
    pub generation: Option<u64>,
    pub resolved_at_monotonic_nanoseconds: u64,
    pub source_revision: String,
    /// Content-addressed revision of the canonical descriptor and every layer digest.
    pub revision: String,
    pub screen_geometry: ScreenGeometry,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    /// Ordered compositing layers. Draw in this order; product code never switches by platform.
    pub layers: Vec<DeviceFrameLayer>,
    /// Hardware buttons on the frame; empty when the source declares none.
    pub buttons: Vec<DeviceFrameButton>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    DeviceFrameLayerRole {
        ShellUnderlay => "shell_underlay",
        ShellOverlay => "shell_overlay",
        DisplayMask => "display_mask",
    }
}

crate::wire_enum! {
    DeviceFrameMaskPolarity {
        VisibleAlpha => "visible_alpha",
        OccludedAlpha => "occluded_alpha",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceFrameCornerRadii {
    #[serde(serialize_with = "crate::numbers")]
    pub top_left: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub top_right: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub bottom_right: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub bottom_left: f64,
}

/// A single real-art layer. `data` is validated against `sha256` before this value is returned.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameLayer {
    pub role: DeviceFrameLayerRole,
    pub mask_polarity: Option<DeviceFrameMaskPolarity>,
    pub pixel_size: ScreenPixelSize,
    pub source_rect: ScreenRect,
    pub destination_rect: ScreenRect,
    pub content_type: String,
    pub data: Vec<u8>,
    pub sha256: String,
}
