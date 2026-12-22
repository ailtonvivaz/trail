//! How a screenshot leaves Trail: its size and encoding, and how a person with a vision difference
//! sees it.

mod color_matrices;
mod delivery;
mod visual_accessibility;

pub use delivery::{DeliveredScreenImage, ScreenCaptureDelivery, ScreenImageFormat, ScreenImageResolution, reduced};
pub use visual_accessibility::{
    LinearRgbMatrix3x3, VisualAccessibilityEffect, VisualAccessibilityLevel, VisualAccessibilityMode,
    VisualAccessibilitySimulation,
};

use image::RgbaImage;
use trail_client_models::{TrailClientError, TrailClientErrorCode, TrailErrorDetail};

fn decode_png(png: &[u8]) -> Result<RgbaImage, TrailClientError> {
    image::load_from_memory_with_format(png, image::ImageFormat::Png)
        .map(|image| image.to_rgba8())
        .map_err(|_| unreadable())
}

fn unreadable() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, "The screenshot is not a readable image.")
        .with_details(vec![TrailErrorDetail::new("field", "png")])
}
