//! Screen geometry, points, screenshots and their validation.

use serde::Serialize;
use trail_base::{TrailError, TrailErrorCode};

pub use trail_api::{DevicePhysicalOrientation, DevicePosture, ScreenOrientation};

use crate::DeviceId;
use crate::wire::number;

pub mod screen_output_limits {
    pub const MAXIMUM_SCREENSHOT_BYTES: usize = 32 * 1_024 * 1_024;
}

fn mismatch(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

/// The display a geometry was measured on.
///
/// `identifier` is the platform's display identity (iOS: the CoreSimulator screen ID). A foldable
/// has `panel_count > 1` and a `posture`. Screenshots and viewport points are upright;
/// `native_pixel_size` is the panel's native (digitizer) buffer and `content_rotation` the number
/// of clockwise quarter turns that bring it upright. Stream frames carry their own shape.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct ScreenDisplay {
    pub identifier: i64,
    pub panel_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub posture: Option<DevicePosture>,
    pub native_pixel_size: ScreenPixelSize,
    pub content_rotation: i64,
}

impl ScreenDisplay {
    pub fn new(
        identifier: i64,
        panel_count: i64,
        posture: Option<DevicePosture>,
        native_pixel_size: ScreenPixelSize,
        content_rotation: i64,
    ) -> Result<Self, TrailError> {
        if !(identifier >= 0 && panel_count >= 1 && (0..=3).contains(&content_rotation)) {
            return Err(mismatch(
                "Screen display identity, panel count or rotation is invalid.",
            ));
        }
        if (panel_count > 1) != posture.is_some() {
            return Err(mismatch("Only a multi-panel display reports a posture."));
        }
        Ok(Self {
            identifier,
            panel_count,
            posture,
            native_pixel_size,
            content_rotation,
        })
    }

    pub fn is_foldable(&self) -> bool {
        self.panel_count > 1
    }

    /// Maps a point normalized in the upright viewport to the same point normalized in the native
    /// buffer, undoing `content_rotation`. Digitizer input and the platform accessibility
    /// hit-test address the native buffer, whatever the interface orientation.
    pub fn native_normalized(&self, u: f64, v: f64) -> (f64, f64) {
        match self.content_rotation.rem_euclid(4) {
            1 => (v, 1.0 - u),
            2 => (1.0 - u, 1.0 - v),
            3 => (1.0 - v, u),
            _ => (u, v),
        }
    }
}

/// The display's official rounded-corner radii, in pixels of the UPRIGHT viewport (the same
/// pixels as `ScreenGeometry::pixel_size`). Corner names follow the upright picture, so a
/// frameless mirror clips with them whatever the interface rotation.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct ScreenCornerRadii {
    #[serde(serialize_with = "number")]
    pub top_left: f64,
    #[serde(serialize_with = "number")]
    pub top_right: f64,
    #[serde(serialize_with = "number")]
    pub bottom_right: f64,
    #[serde(serialize_with = "number")]
    pub bottom_left: f64,
}

impl ScreenCornerRadii {
    pub fn new(
        top_left: f64,
        top_right: f64,
        bottom_right: f64,
        bottom_left: f64,
    ) -> Result<Self, TrailError> {
        let values = [top_left, top_right, bottom_right, bottom_left];
        if !values.iter().all(|v| v.is_finite() && *v >= 0.0) {
            return Err(mismatch(
                "Screen corner radii must be finite and non-negative.",
            ));
        }
        Ok(Self {
            top_left,
            top_right,
            bottom_right,
            bottom_left,
        })
    }

    pub fn is_zero(&self) -> bool {
        self.top_left == 0.0
            && self.top_right == 0.0
            && self.bottom_right == 0.0
            && self.bottom_left == 0.0
    }

    /// The radii after the picture is resampled uniformly by `factor` (an encoded stream).
    pub fn scaled(&self, factor: f64) -> Result<Self, TrailError> {
        Self::new(
            self.top_left * factor,
            self.top_right * factor,
            self.bottom_right * factor,
            self.bottom_left * factor,
        )
    }

    /// The radii after the picture turns `quarter_turns` clockwise quarter turns (negative turns go
    /// counter-clockwise): each corner moves to where the turn carries it.
    pub fn turned(&self, quarter_turns: i64) -> Self {
        let corners = [
            self.top_left,
            self.top_right,
            self.bottom_right,
            self.bottom_left,
        ];
        let shift = quarter_turns.rem_euclid(4) as usize;
        let moved = |i: usize| corners[(i + 4 - shift) % 4];
        Self {
            top_left: moved(0),
            top_right: moved(1),
            bottom_right: moved(2),
            bottom_left: moved(3),
        }
    }
}

/// One point in the screen's own coordinate space, in points (not normalized, not pixels).
///
/// It exists for `AXActivationPoint`: the point UIKit itself would use to activate an element. The
/// centre of an element's frame is NOT a substitute: on a settings row the frame spans the whole
/// row and its centre lands on the label, where a tap does nothing, while the activation point
/// lands on the control.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[non_exhaustive]
pub struct ScreenPoint {
    #[serde(serialize_with = "number")]
    pub x: f64,
    #[serde(serialize_with = "number")]
    pub y: f64,
}

impl ScreenPoint {
    pub fn new(x: f64, y: f64) -> Result<Self, TrailError> {
        if !(x.is_finite() && y.is_finite()) {
            return Err(mismatch("Screen points must contain finite coordinates."));
        }
        Ok(Self { x, y })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[non_exhaustive]
pub struct ScreenRect {
    #[serde(serialize_with = "number")]
    pub x: f64,
    #[serde(serialize_with = "number")]
    pub y: f64,
    #[serde(serialize_with = "number")]
    pub width: f64,
    #[serde(serialize_with = "number")]
    pub height: f64,
}

impl ScreenRect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Result<Self, TrailError> {
        let finite = [x, y, width, height].iter().all(|v| v.is_finite());
        if !(finite && width >= 0.0 && height >= 0.0) {
            return Err(mismatch(
                "Screen rectangles must contain finite, non-negative dimensions.",
            ));
        }
        Ok(Self {
            x,
            y,
            width,
            height,
        })
    }

    pub fn is_empty(&self) -> bool {
        self.width == 0.0 || self.height == 0.0
    }

    pub(crate) fn center(&self) -> ScreenPoint {
        ScreenPoint {
            x: self.x + self.width / 2.0,
            y: self.y + self.height / 2.0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct ScreenPixelSize {
    pub width: i64,
    pub height: i64,
}

impl ScreenPixelSize {
    pub fn new(width: i64, height: i64) -> Result<Self, TrailError> {
        if !(width > 0 && height > 0) {
            return Err(mismatch("Screen pixel dimensions must be positive."));
        }
        Ok(Self { width, height })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct ScreenGeometry {
    pub viewport_in_screen_points: ScreenRect,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pixel_size: Option<ScreenPixelSize>,
    #[serde(serialize_with = "number")]
    pub scale: f64,
    pub orientation: ScreenOrientation,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_physical_orientation: Option<DevicePhysicalOrientation>,
    /// Display identity, posture and native-buffer rotation; absent when the platform does not
    /// report them. A posture change is a geometry change.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display: Option<ScreenDisplay>,
    /// The display's official corner radii in upright pixels; `None` when the platform did not say.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub corner_radii: Option<ScreenCornerRadii>,
}

impl ScreenGeometry {
    pub fn new(
        viewport_in_screen_points: ScreenRect,
        pixel_size: Option<ScreenPixelSize>,
        scale: f64,
        device_physical_orientation: Option<DevicePhysicalOrientation>,
        display: Option<ScreenDisplay>,
        corner_radii: Option<ScreenCornerRadii>,
    ) -> Result<Self, TrailError> {
        let viewport = viewport_in_screen_points;
        if viewport.is_empty() || !scale.is_finite() || scale <= 0.0 {
            return Err(mismatch(
                "Screen geometry must contain a non-empty viewport and positive scale.",
            ));
        }
        if let Some(size) = pixel_size {
            let coherent = (size.width as f64 - viewport.width * scale).abs() <= 1.0
                && (size.height as f64 - viewport.height * scale).abs() <= 1.0;
            if !coherent {
                return Err(mismatch(
                    "Screen point, pixel and scale dimensions are incoherent.",
                )
                .detail("points", format!("{:?}x{:?}", viewport.width, viewport.height))
                .detail("pixels", format!("{}x{}", size.width, size.height))
                .detail("scale", format!("{scale:?}")));
            }
        }
        if let (Some(display), Some(size)) = (display, pixel_size) {
            let quarter_turned = display.content_rotation % 2 == 1;
            let native = display.native_pixel_size;
            let (native_width, native_height) = if quarter_turned {
                (native.height, native.width)
            } else {
                (native.width, native.height)
            };
            // The pixels are the panel's native buffer upright, possibly resampled by a producer
            // (an encoded stream is capped in size): same shape, any uniform scale.
            let resampled = size.width as f64 / native_width as f64;
            let matches = native_width > 0
                && resampled.is_finite()
                && (native_height as f64 * resampled - size.height as f64).abs() <= 2.0;
            if !matches {
                return Err(mismatch(
                    "The display's native buffer does not match the upright pixels.",
                ));
            }
        }
        let orientation = if viewport.width < viewport.height {
            ScreenOrientation::Portrait
        } else if viewport.width > viewport.height {
            ScreenOrientation::Landscape
        } else {
            ScreenOrientation::Unknown
        };
        Ok(Self {
            viewport_in_screen_points,
            pixel_size,
            scale,
            orientation,
            device_physical_orientation,
            display,
            corner_radii,
        })
    }

    /// The same geometry with `corner_radii` (`None` clears them).
    pub fn with_corner_radii(
        &self,
        corner_radii: Option<ScreenCornerRadii>,
    ) -> Result<Self, TrailError> {
        Self::new(
            self.viewport_in_screen_points,
            self.pixel_size,
            self.scale,
            self.device_physical_orientation,
            self.display,
            corner_radii,
        )
    }

    /// The device posture, when the device is foldable.
    pub fn posture(&self) -> Option<DevicePosture> {
        self.display.and_then(|d| d.posture)
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ScreenInfo {
    pub device_id: DeviceId,
    pub geometry: ScreenGeometry,
    pub session_id: String,
    pub generation: u64,
    pub captured_at_monotonic_nanoseconds: u64,
}

impl ScreenInfo {
    pub fn new(
        device_id: DeviceId,
        geometry: ScreenGeometry,
        session_id: impl Into<String>,
        generation: u64,
        captured_at_monotonic_nanoseconds: u64,
    ) -> Result<Self, TrailError> {
        let session_id = session_id.into();
        if session_id.is_empty() || generation == 0 {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Screen provenance must identify a live Session generation.",
            ));
        }
        Ok(Self {
            device_id,
            geometry,
            session_id,
            generation,
            captured_at_monotonic_nanoseconds,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PlatformScreenshot {
    pub png: Vec<u8>,
    pub geometry: ScreenGeometry,
    pub sha256: String,
}

impl PlatformScreenshot {
    pub fn new(
        png: Vec<u8>,
        geometry: ScreenGeometry,
        sha256: impl Into<String>,
    ) -> Result<Self, TrailError> {
        let sha256 = sha256.into();
        if png.is_empty() || png.len() > screen_output_limits::MAXIMUM_SCREENSHOT_BYTES {
            return Err(mismatch("The screenshot exceeded the bounded PNG payload."));
        }
        let hex = |b: u8| matches!(b, b'0'..=b'9' | b'a'..=b'f');
        if !(sha256.len() == 64 && sha256.bytes().all(hex)) {
            return Err(mismatch("The screenshot SHA-256 digest is malformed."));
        }
        let parsed = png_pixel_size(&png)?;
        if geometry.pixel_size != Some(parsed) {
            return Err(mismatch(
                "The screenshot PNG dimensions do not match its declared geometry.",
            ));
        }
        Ok(Self {
            png,
            geometry,
            sha256,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ScreenCapture {
    pub device_id: DeviceId,
    pub png: Vec<u8>,
    pub geometry: ScreenGeometry,
    pub sha256: String,
    pub session_id: String,
    pub generation: u64,
    pub captured_at_monotonic_nanoseconds: u64,
}

impl ScreenCapture {
    pub fn new(
        device_id: DeviceId,
        platform: PlatformScreenshot,
        session_id: impl Into<String>,
        generation: u64,
        captured_at_monotonic_nanoseconds: u64,
    ) -> Result<Self, TrailError> {
        let session_id = session_id.into();
        if session_id.is_empty() || generation == 0 {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Screenshot provenance must identify a live Session generation.",
            ));
        }
        Ok(Self {
            device_id,
            png: platform.png,
            geometry: platform.geometry,
            sha256: platform.sha256,
            session_id,
            generation,
            captured_at_monotonic_nanoseconds,
        })
    }
}

/// The pixel size in a PNG's `IHDR` header.
pub fn png_pixel_size(data: &[u8]) -> Result<ScreenPixelSize, TrailError> {
    const SIGNATURE: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];
    if data.len() < 24 || data[..8] != SIGNATURE || &data[12..16] != b"IHDR" {
        return Err(mismatch(
            "The screenshot payload is not a valid PNG header.",
        ));
    }
    let read = |at: usize| {
        data[at..at + 4]
            .iter()
            .fold(0u32, |value, &byte| (value << 8) | u32::from(byte))
    };
    ScreenPixelSize::new(i64::from(read(16)), i64::from(read(20)))
}
