//! The screen in points, and where each side's coordinates fall on it. Frames and touches are
//! converted per axis between the driver's space and the picture.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionComponentFailure};

#[derive(Debug, Clone)]
pub(crate) struct Surface {
    pub(crate) geometry: ScreenGeometry,
    /// The size of the same screen in the units the driver reads frames and takes touches in.
    pub(crate) driver_width: f64,
    pub(crate) driver_height: f64,
}

impl Surface {
    /// iOS drivers work in points, which the picture may not be an exact multiple of.
    pub(crate) fn ios(pixels: ScreenPixelSize, window_width: f64, window_height: f64) -> TrailResult<Self> {
        if window_width.is_nan() || window_height.is_nan() || window_width <= 0.0 || window_height <= 0.0 {
            return Err(unreadable());
        }
        let scale = pixels.height as f64 / window_height;
        Self::new(pixels, scale, window_width, window_height)
    }

    /// Android drivers work in pixels; a point is a dp.
    pub(crate) fn android(pixels: ScreenPixelSize, density_dpi: f64) -> TrailResult<Self> {
        if density_dpi.is_nan() || density_dpi <= 0.0 {
            return Err(unreadable());
        }
        Self::new(pixels, density_dpi / 160.0, pixels.width as f64, pixels.height as f64)
    }

    fn new(pixels: ScreenPixelSize, scale: f64, driver_width: f64, driver_height: f64) -> TrailResult<Self> {
        let viewport = ScreenRect::new(0.0, 0.0, pixels.width as f64 / scale, pixels.height as f64 / scale)?;
        let geometry = ScreenGeometry::new(viewport, Some(pixels), scale, None, None, None)?;
        Ok(Self { geometry, driver_width, driver_height })
    }

    /// A rectangle the driver reported, in points.
    pub(crate) fn frame(&self, x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
        let across = self.geometry.viewport_in_screen_points.width / self.driver_width;
        let down = self.geometry.viewport_in_screen_points.height / self.driver_height;
        let size = |value: f64| if value.is_finite() { value.max(0.0) } else { 0.0 };
        let position = |value: f64| if value.is_finite() { value } else { 0.0 };
        let (x, y) = (position(x * across), position(y * down));
        let (width, height) = (size(width * across), size(height * down));
        let mut frame = self.geometry.viewport_in_screen_points;
        (frame.x, frame.y, frame.width, frame.height) = (x, y, width, height);
        frame
    }

    /// Where the driver is told to touch.
    pub(crate) fn driver_point(&self, point: NormalizedPoint) -> (f64, f64) {
        let inside = |fraction: f64, size: f64| (fraction * size).round().clamp(0.0, (size - 1.0).max(0.0));
        (inside(point.x, self.driver_width), inside(point.y, self.driver_height))
    }
}

pub(crate) fn unreadable() -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, "The server's answer about the screen could not be read.")
        .generation_intact()
}
