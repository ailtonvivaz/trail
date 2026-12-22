//! The bytes an agent receives, the same for the MCP result and the CLI file.

use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::PngEncoder;
use image::imageops::FilterType;
use image::{DynamicImage, RgbaImage};
use trail_client_models::{ScreenCapture, TrailClientError, TrailClientErrorCode};

use super::{VisualAccessibilitySimulation, decode_png, unreadable};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenImageResolution {
    /// Longest side 1024 px, JPEG quality 0.75: enough to read the screen at a fraction of the bytes.
    #[default]
    Default,
    /// The captured PNG, untouched.
    Native,
}

impl ScreenImageResolution {
    pub const ALL: [Self; 2] = [Self::Default, Self::Native];
    pub const REDUCED_MAX_SIDE: u32 = 1024;
    pub const REDUCED_QUALITY: f64 = 0.75;

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::Native => "native",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|resolution| resolution.as_str() == raw)
    }
}

/// The encoding of a reduced screenshot. `native` is always the captured PNG.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScreenImageFormat {
    Png,
    Jpeg,
}

impl ScreenImageFormat {
    pub fn mime_type(self) -> &'static str {
        match self {
            Self::Png => "image/png",
            Self::Jpeg => "image/jpeg",
        }
    }

    pub fn file_extension(self) -> &'static str {
        match self {
            Self::Png => "png",
            Self::Jpeg => "jpg",
        }
    }
}

/// The bytes an agent receives, with the type they are in.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeliveredScreenImage {
    pub data: Vec<u8>,
    pub mime_type: &'static str,
    pub file_extension: &'static str,
}

pub trait ScreenCaptureDelivery {
    /// The screenshot as delivered: the vision simulation (when asked) is applied to the full
    /// frame first, then the frame is reduced unless `resolution` is native.
    fn delivered_image(
        &self,
        simulation: Option<&VisualAccessibilitySimulation>,
        resolution: ScreenImageResolution,
        format: ScreenImageFormat,
    ) -> Result<DeliveredScreenImage, TrailClientError>;

    /// The screenshot as a person with this vision difference sees it.
    fn png_simulating(&self, simulation: &VisualAccessibilitySimulation) -> Result<Vec<u8>, TrailClientError>;
}

impl ScreenCaptureDelivery for ScreenCapture {
    fn delivered_image(
        &self,
        simulation: Option<&VisualAccessibilitySimulation>,
        resolution: ScreenImageResolution,
        format: ScreenImageFormat,
    ) -> Result<DeliveredScreenImage, TrailClientError> {
        let source = match simulation {
            Some(simulation) => self.png_simulating(simulation)?,
            None => self.png.clone(),
        };
        let data = match resolution {
            ScreenImageResolution::Native if format != ScreenImageFormat::Png => {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "The native resolution is the captured PNG; use a .png path or drop resolution native.",
                ));
            }
            ScreenImageResolution::Native => source,
            ScreenImageResolution::Default => reduced(
                &source,
                ScreenImageResolution::REDUCED_MAX_SIDE,
                format,
                ScreenImageResolution::REDUCED_QUALITY,
            )?,
        };
        Ok(DeliveredScreenImage { data, mime_type: format.mime_type(), file_extension: format.file_extension() })
    }

    fn png_simulating(&self, simulation: &VisualAccessibilitySimulation) -> Result<Vec<u8>, TrailClientError> {
        simulation.resolved_effect().applying_to_png(&self.png, self.geometry.scale)
    }
}

/// Scales the image down so its longest side is at most `max_side` (never up) and encodes it
/// (`quality`, 0 to 1, applies to JPEG only).
pub fn reduced(
    png: &[u8],
    max_side: u32,
    format: ScreenImageFormat,
    quality: f64,
) -> Result<Vec<u8>, TrailClientError> {
    let mut image = decode_png(png)?;
    let longest = image.width().max(image.height());
    if longest > max_side {
        let side = |length: u32| {
            let scaled = (f64::from(length) * f64::from(max_side) / f64::from(longest)).round();
            (scaled as u32).max(1)
        };
        let (width, height) = (side(image.width()), side(image.height()));
        image = image::imageops::resize(&image, width, height, FilterType::CatmullRom);
    }
    encode(image, format, quality)
}

pub(super) fn encode(image: RgbaImage, format: ScreenImageFormat, quality: f64) -> Result<Vec<u8>, TrailClientError> {
    let mut output = Vec::new();
    let image = DynamicImage::ImageRgba8(image);
    let written = match format {
        ScreenImageFormat::Png => image.write_with_encoder(PngEncoder::new(&mut output)),
        ScreenImageFormat::Jpeg => {
            let quality = (quality * 100.0).round().clamp(1.0, 100.0) as u8;
            // JPEG has no alpha channel.
            DynamicImage::ImageRgb8(image.to_rgb8())
                .write_with_encoder(JpegEncoder::new_with_quality(&mut output, quality))
        }
    };
    written.map_err(|_| unreadable())?;
    Ok(output)
}
