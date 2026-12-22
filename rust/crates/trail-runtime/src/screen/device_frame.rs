//! The device's physical shell as ordered compositing layers, and the seams that resolve it.

use std::fmt::Write as _;

use async_trait::async_trait;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::{ScreenGeometry, ScreenPixelSize, ScreenRect};
use crate::DeviceId;
use crate::input::HardwareButton;
use crate::session::DeviceSessionConnection;
use crate::text::trimmed;
use crate::wire::number;

pub mod device_frame_limits {
    pub const MAXIMUM_LAYERS: usize = 8;
    pub const MAXIMUM_ASSET_BYTES: usize = 32 * 1_024 * 1_024;
    pub const MAXIMUM_TOTAL_ASSET_BYTES: usize = 64 * 1_024 * 1_024;
    pub const MAXIMUM_SOURCE_REVISION_LENGTH: usize = 256;
}

fn invalid(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

/// Binary fields travel as base64 text.
mod base64_bytes {
    use super::{Deserialize, STANDARD};
    use base64::Engine as _;
    use serde::{Deserializer, Serializer, de::Error};

    pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(deserializer)?;
        STANDARD.decode(text).map_err(D::Error::custom)
    }
}

/// Provider-neutral compositing roles. Product layers never branch on iOS or Android.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceFrameLayerRole {
    ShellUnderlay,
    ShellOverlay,
    DisplayMask,
}

impl DeviceFrameLayerRole {
    pub const ALL: [Self; 3] = [Self::ShellUnderlay, Self::ShellOverlay, Self::DisplayMask];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ShellUnderlay => "shell_underlay",
            Self::ShellOverlay => "shell_overlay",
            Self::DisplayMask => "display_mask",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceFrameMaskPolarity {
    /// Opaque pixels are visible display content.
    VisibleAlpha,
    /// Opaque pixels are physical occlusions that must be subtracted from the display.
    OccludedAlpha,
}

impl DeviceFrameMaskPolarity {
    pub const ALL: [Self; 2] = [Self::VisibleAlpha, Self::OccludedAlpha];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::VisibleAlpha => "visible_alpha",
            Self::OccludedAlpha => "occluded_alpha",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct DeviceFrameCornerRadii {
    #[serde(serialize_with = "number")]
    pub top_left: f64,
    #[serde(serialize_with = "number")]
    pub top_right: f64,
    #[serde(serialize_with = "number")]
    pub bottom_right: f64,
    #[serde(serialize_with = "number")]
    pub bottom_left: f64,
}

impl DeviceFrameCornerRadii {
    pub fn new(
        top_left: f64,
        top_right: f64,
        bottom_right: f64,
        bottom_left: f64,
    ) -> TrailResult<Self> {
        let values = [top_left, top_right, bottom_right, bottom_left];
        if !values.iter().all(|v| v.is_finite() && *v >= 0.0) {
            return Err(invalid(
                "Device frame corner radii must be finite and non-negative.",
            ));
        }
        Ok(Self {
            top_left,
            top_right,
            bottom_right,
            bottom_left,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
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

fn validate_rect(rect: &ScreenRect, name: &str, width: f64, height: f64) -> TrailResult<()> {
    let finite = [rect.x, rect.y, rect.width, rect.height]
        .iter()
        .all(|v| v.is_finite());
    let fits = finite
        && rect.x >= 0.0
        && rect.y >= 0.0
        && rect.width > 0.0
        && rect.height > 0.0
        && rect.x + rect.width <= width
        && rect.y + rect.height <= height;
    if !fits {
        return Err(invalid(format!(
            "The device frame {name} rectangle must fit inside its coordinate space."
        )));
    }
    Ok(())
}

impl DeviceFrameLayer {
    /// `source_rect` defaults to the whole image.
    pub fn new(
        role: DeviceFrameLayerRole,
        mask_polarity: Option<DeviceFrameMaskPolarity>,
        pixel_size: ScreenPixelSize,
        source_rect: Option<ScreenRect>,
        destination_rect: ScreenRect,
        content_type: &str,
        data: Vec<u8>,
    ) -> TrailResult<Self> {
        match role {
            DeviceFrameLayerRole::DisplayMask => {
                if mask_polarity.is_none() {
                    return Err(invalid(
                        "A device frame display mask must declare its alpha polarity.",
                    ));
                }
            }
            DeviceFrameLayerRole::ShellUnderlay | DeviceFrameLayerRole::ShellOverlay => {
                if mask_polarity.is_some() {
                    return Err(invalid(
                        "Only a device frame display mask may declare alpha polarity.",
                    ));
                }
            }
        }
        let content_type = trimmed(content_type).to_lowercase();
        if !content_type.starts_with("image/") {
            return Err(invalid(
                "A device frame layer must use an image content type.",
            ));
        }
        if data.is_empty() || data.len() > device_frame_limits::MAXIMUM_ASSET_BYTES {
            return Err(invalid("A device frame layer must be non-empty and bounded.").detail(
                "maximumBytes",
                device_frame_limits::MAXIMUM_ASSET_BYTES.to_string(),
            ));
        }
        let (width, height) = (pixel_size.width as f64, pixel_size.height as f64);
        let source_rect = match source_rect {
            Some(rect) => rect,
            None => ScreenRect::new(0.0, 0.0, width, height)?,
        };
        validate_rect(&source_rect, "source", width, height)?;
        let mut sha256 = String::with_capacity(64);
        for byte in Sha256::digest(&data) {
            // Writing to a `String` cannot fail.
            let _ = write!(sha256, "{byte:02x}");
        }
        Ok(Self {
            role,
            mask_polarity,
            pixel_size,
            source_rect,
            destination_rect,
            content_type,
            data,
            sha256,
        })
    }
}

/// A small PNG carried inline with its frame: a button's cap is a few kilobytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DeviceFrameInlineImage {
    #[serde(rename = "pixelSize")]
    pub pixel_size: ScreenPixelSize,
    #[serde(with = "base64_bytes")]
    pub data: Vec<u8>,
}

impl DeviceFrameInlineImage {
    pub const MAXIMUM_BYTES: usize = 256 * 1_024;

    pub fn new(pixel_size: ScreenPixelSize, data: Vec<u8>) -> TrailResult<Self> {
        if data.is_empty() || data.len() > Self::MAXIMUM_BYTES {
            return Err(invalid(
                "A device frame button image must be a non-empty, bounded PNG.",
            ));
        }
        Ok(Self { pixel_size, data })
    }
}

/// Where a cap behind the case may show: `image` is opaque where the case is fully transparent,
/// over `rect` (frame pixels, the cap's travel plus room for a rim around it). The case's
/// translucent edge so stays a light outline around the cap instead of darkening it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceFrameButtonWell {
    pub rect: ScreenRect,
    pub image: DeviceFrameInlineImage,
}

/// A button's cap, drawn apart from the shell so it can slide out under the pointer and change
/// when pressed, as the Simulator does. Rects are in frame pixels.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceFrameButtonArtwork {
    /// Where the cap rests.
    pub rest_rect: ScreenRect,
    /// Where the cap slides to under the pointer.
    pub revealed_rect: ScreenRect,
    pub image: DeviceFrameInlineImage,
    /// The cap while held down; `None` draws `image`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pressed_image: Option<DeviceFrameInlineImage>,
    /// For a cap behind the case: where it may show. `None` for a cap drawn over the case.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub well: Option<DeviceFrameButtonWell>,
}

impl DeviceFrameButtonArtwork {
    /// The area the cap travels over.
    pub fn travel_rect(&self) -> ScreenRect {
        let (rest, revealed) = (&self.rest_rect, &self.revealed_rect);
        let min_x = rest.x.min(revealed.x);
        let min_y = rest.y.min(revealed.y);
        let max_x = (rest.x + rest.width).max(revealed.x + revealed.width);
        let max_y = (rest.y + rest.height).max(revealed.y + revealed.height);
        // Both rects are valid, so the union is too.
        ScreenRect::new(min_x, min_y, max_x - min_x, max_y - min_y).unwrap_or(*rest)
    }
}

/// A hardware button drawn on a frame: where to press it, in frame pixels, and its cap.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameButton {
    pub button: HardwareButton,
    pub rect: ScreenRect,
    /// `None` when the cap is baked into the shell or the source draws none.
    pub artwork: Option<DeviceFrameButtonArtwork>,
}

/// The parts of a [`PlatformDeviceFrame`], before validation.
#[derive(Debug, Clone)]
pub struct PlatformDeviceFrameFields {
    pub screen_geometry: ScreenGeometry,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    pub source_revision: String,
    pub layers: Vec<DeviceFrameLayer>,
    pub buttons: Vec<DeviceFrameButton>,
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PlatformDeviceFrame {
    /// Geometry from the same authenticated connection used by the live screen epoch.
    pub screen_geometry: ScreenGeometry,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    /// Opaque provider revision. It contains no host path and changes with source art or
    /// orientation.
    pub source_revision: String,
    /// Ordered, provider-neutral compositing layers.
    pub layers: Vec<DeviceFrameLayer>,
    /// Hardware buttons drawn on this frame, already turned with it.
    pub buttons: Vec<DeviceFrameButton>,
}

impl PlatformDeviceFrame {
    pub fn new(fields: PlatformDeviceFrameFields) -> TrailResult<Self> {
        let PlatformDeviceFrameFields {
            screen_geometry,
            frame_size,
            display_rect,
            corner_radii,
            source_revision,
            layers,
            buttons,
        } = fields;
        if layers.is_empty() || layers.len() > device_frame_limits::MAXIMUM_LAYERS {
            return Err(invalid(
                "A device frame must contain a bounded set of compositing layers.",
            ));
        }
        if layers
            .iter()
            .all(|l| l.role == DeviceFrameLayerRole::DisplayMask)
        {
            return Err(invalid(
                "A device frame must contain physical shell artwork.",
            ));
        }
        let source_revision = trimmed(&source_revision).to_owned();
        if source_revision.is_empty()
            || source_revision.len() > device_frame_limits::MAXIMUM_SOURCE_REVISION_LENGTH
        {
            return Err(invalid(
                "A device frame must declare a bounded source revision.",
            ));
        }
        let (width, height) = (frame_size.width as f64, frame_size.height as f64);
        validate_rect(&display_rect, "display", width, height)?;
        let mut total_bytes = 0;
        for layer in &layers {
            validate_rect(&layer.destination_rect, "destination", width, height)?;
            total_bytes += layer.data.len();
        }
        if total_bytes > device_frame_limits::MAXIMUM_TOTAL_ASSET_BYTES {
            return Err(invalid(
                "The combined device frame layers exceed the bounded payload size.",
            ));
        }
        let maximum_radius = display_rect.width.min(display_rect.height) / 2.0;
        let radii = [
            corner_radii.top_left,
            corner_radii.top_right,
            corner_radii.bottom_right,
            corner_radii.bottom_left,
        ];
        if !radii.iter().all(|r| *r <= maximum_radius) {
            return Err(invalid(
                "Device frame corner radii must fit inside the display rectangle.",
            ));
        }
        for button in &buttons {
            validate_rect(&button.rect, "button", width, height)?;
            if let Some(artwork) = &button.artwork {
                let well = artwork.well.as_ref().map(|w| &w.rect);
                for rect in [&artwork.rest_rect, &artwork.revealed_rect]
                    .into_iter()
                    .chain(well)
                {
                    validate_rect(rect, "button artwork", width, height)?;
                }
            }
        }
        Ok(Self {
            screen_geometry,
            frame_size,
            display_rect,
            corner_radii,
            source_revision,
            layers,
            buttons,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeviceFrameSnapshot {
    pub device_id: DeviceId,
    pub frame: PlatformDeviceFrame,
    pub session_id: String,
    pub generation: u64,
    pub resolved_at_monotonic_nanoseconds: u64,
}

/// The authenticated connection that owns the framebuffer also owns its physical frame.
/// Resolution is finite and side-effect free; unavailable host assets return `None`.
#[async_trait]
pub trait DeviceFrameOutputConnection: DeviceSessionConnection {
    async fn resolve_device_frame(&self) -> TrailResult<Option<PlatformDeviceFrame>>;
}

/// Optional adapter capability: the device's physical shell in its natural portrait orientation,
/// read from host metadata alone (the iOS device type's DeviceKit chrome, the Android AVD skin).
///
/// It needs no Session and no started device, so a client shows the real shell while the device
/// is stopped, booting or still preparing its Session. The Session-scoped
/// `DeviceFrameOutputConnection` stays the authority for the live, rotated shell.
#[async_trait]
pub trait DeviceShellFrameProvider: Send + Sync {
    async fn resolve_shell_frame(
        &self,
        device_id: &DeviceId,
    ) -> TrailResult<Option<PlatformDeviceFrame>>;
}
