use std::fmt;
use std::path::Path;

use serde::{Deserialize, Serialize};
use trail_tools::CameraSourceFit;

use crate::native::image::CameraImage;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CameraFrameFit {
    Contain,
    Cover,
}

impl From<CameraSourceFit> for CameraFrameFit {
    fn from(fit: CameraSourceFit) -> Self {
        match fit {
            CameraSourceFit::Contain => Self::Contain,
            CameraSourceFit::Cover => Self::Cover,
        }
    }
}

impl CameraFrameFit {
    pub fn tool_value(self) -> CameraSourceFit {
        match self {
            Self::Contain => CameraSourceFit::Contain,
            Self::Cover => CameraSourceFit::Cover,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CameraPixelRect {
    pub x: i64,
    pub y: i64,
    pub width: i64,
    pub height: i64,
}

impl CameraPixelRect {
    pub fn new(x: i64, y: i64, width: i64, height: i64) -> Self {
        Self { x, y, width, height }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CameraCompositionError {
    InvalidGeometry,
    InvalidSafeArea,
    InvalidImage(String),
    AllocationFailed,
    SizeOverflow,
}

impl fmt::Display for CameraCompositionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidGeometry => f.write_str("invalidGeometry"),
            Self::InvalidSafeArea => f.write_str("invalidSafeArea"),
            Self::InvalidImage(what) => write!(f, "invalidImage(\"{what}\")"),
            Self::AllocationFailed => f.write_str("allocationFailed"),
            Self::SizeOverflow => f.write_str("sizeOverflow"),
        }
    }
}

impl std::error::Error for CameraCompositionError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraPixelGeometry {
    pub width: i64,
    pub height: i64,
    pub safe_area: CameraPixelRect,
}

impl CameraPixelGeometry {
    pub fn new(width: i64, height: i64, safe_area: Option<CameraPixelRect>) -> Result<Self, CameraCompositionError> {
        if width <= 0 || height <= 0 {
            return Err(CameraCompositionError::InvalidGeometry);
        }
        let safe = safe_area.unwrap_or(CameraPixelRect::new(0, 0, width, height));
        let fits = |origin: i64, length: i64, limit: i64| {
            origin >= 0 && length > 0 && origin.checked_add(length).is_some_and(|end| end <= limit)
        };
        if !fits(safe.x, safe.width, width) || !fits(safe.y, safe.height, height) {
            return Err(CameraCompositionError::InvalidSafeArea);
        }
        Ok(Self { width, height, safe_area: safe })
    }

    /// A 4:3 sensor with the same orientation as the simulated screen.
    pub fn camera_sensor(
        screen_width: i64,
        screen_height: i64,
        long_side: i64,
    ) -> Result<Self, CameraCompositionError> {
        if screen_width <= 0 || screen_height <= 0 || long_side <= 0 {
            return Err(CameraCompositionError::InvalidGeometry);
        }
        let short_side = (long_side as f64 * 0.75).round() as i64;
        let portrait = screen_height >= screen_width;
        let (width, height) = if portrait { (short_side, long_side) } else { (long_side, short_side) };

        let screen_aspect = screen_width as f64 / screen_height as f64;
        let frame_aspect = width as f64 / height as f64;
        let (safe_width, safe_height) = if frame_aspect > screen_aspect {
            ((height as f64 * screen_aspect).round() as i64, height)
        } else {
            (width, (width as f64 / screen_aspect).round() as i64)
        };
        let safe_area =
            CameraPixelRect::new((width - safe_width) / 2, (height - safe_height) / 2, safe_width, safe_height);
        Self::new(width, height, Some(safe_area))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComposedCameraFrame {
    pub width: i64,
    pub height: i64,
    pub bgra: Vec<u8>,
    pub content: CameraPixelRect,
}

pub struct CameraFrameComposer;

impl CameraFrameComposer {
    pub fn load_image(path: &Path) -> Result<CameraImage, CameraCompositionError> {
        CameraImage::load(path).ok_or_else(|| CameraCompositionError::InvalidImage(path.display().to_string()))
    }

    /// Composes an image into the canonical BGRA camera sensor.
    ///
    /// Scaling is computed against the full sensor frame, as a real camera sensor does: `contain`
    /// touches the sensor's full width or height without margins on four sides, and `cover` fills
    /// the whole sensor. Apps apply their own viewport crop (`videoGravity`) on top. The picture is
    /// resampled with high quality straight into the final BGRA buffer.
    pub fn compose(
        source: &CameraImage,
        geometry: CameraPixelGeometry,
        fit: CameraFrameFit,
        mirror: bool,
    ) -> Result<ComposedCameraFrame, CameraCompositionError> {
        let (source_width, source_height) = (source.width(), source.height());
        if source_width == 0 || source_height == 0 {
            return Err(CameraCompositionError::InvalidImage("empty image".to_owned()));
        }
        let (width, height) = (geometry.width, geometry.height);
        let byte_count = width
            .checked_mul(height)
            .and_then(|pixels| pixels.checked_mul(4))
            .and_then(|bytes| usize::try_from(bytes).ok())
            .ok_or(CameraCompositionError::SizeOverflow)?;

        let scale_x = width as f64 / source_width as f64;
        let scale_y = height as f64 / source_height as f64;
        let scale = match fit {
            CameraFrameFit::Cover => scale_x.max(scale_y),
            CameraFrameFit::Contain => scale_x.min(scale_y),
        };
        // The axes are never clamped on their own: cover commonly exceeds the frame on one of
        // them. The destination keeps the source aspect ratio and the context clips the overflow.
        let draw_width = ((source_width as f64 * scale).round() as i64).max(1);
        let draw_height = ((source_height as f64 * scale).round() as i64).max(1);
        let content = CameraPixelRect::new(
            ((width - draw_width) as f64 / 2.0).round() as i64,
            ((height - draw_height) as f64 / 2.0).round() as i64,
            draw_width,
            draw_height,
        );

        // Kept out of reach of an allocation the process cannot survive.
        let mut pixels = Vec::new();
        pixels.try_reserve_exact(byte_count).map_err(|_| CameraCompositionError::AllocationFailed)?;
        pixels.resize(byte_count, 0);
        if !source.draw_into(&mut pixels, geometry, content, mirror) {
            return Err(CameraCompositionError::AllocationFailed);
        }
        Ok(ComposedCameraFrame { width, height, bgra: pixels, content })
    }

    pub(crate) fn dimension(value: i64) -> usize {
        usize::try_from(value).unwrap_or(0)
    }
}

#[cfg(test)]
#[path = "tests/camera_frame_composer.rs"]
mod tests;
