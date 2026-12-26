//! How a person with a vision difference sees the screen. The Desktop applies it to the mirror; the
//! CLI and MCP apply it to a screenshot.

use image::RgbaImage;
use trail_client_models::{TrailClientError, TrailClientErrorCode};

use super::color_matrices::{DEUTAN, PROTAN, TRITAN};
use super::decode_png;
use super::delivery::{ScreenImageFormat, encode};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VisualAccessibilityMode {
    Normal,
    Blurred,
    Protan,
    Deutan,
    Tritan,
    Grayscale,
}

impl VisualAccessibilityMode {
    pub const ALL: [Self; 6] = [Self::Normal, Self::Blurred, Self::Protan, Self::Deutan, Self::Tritan, Self::Grayscale];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Normal => "normal",
            Self::Blurred => "blurred",
            Self::Protan => "protan",
            Self::Deutan => "deutan",
            Self::Tritan => "tritan",
            Self::Grayscale => "grayscale",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|mode| mode.as_str() == raw)
    }

    pub fn is_color_vision_simulation(self) -> bool {
        matches!(self, Self::Protan | Self::Deutan | Self::Tritan)
    }
}

/// Color severity or blur intensity, 0 through 10.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct VisualAccessibilityLevel(u8);

impl VisualAccessibilityLevel {
    pub const ZERO: Self = Self(0);
    pub const FIVE: Self = Self(5);
    pub const TEN: Self = Self(10);

    pub fn new(value: i64) -> Option<Self> {
        u8::try_from(value).ok().filter(|value| *value <= 10).map(Self)
    }

    pub fn value(self) -> u8 {
        self.0
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct LinearRgbMatrix3x3(pub [f64; 9]);

impl LinearRgbMatrix3x3 {
    pub const IDENTITY: Self = Self([1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0]);
    pub const GRAYSCALE: Self = Self([0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722]);

    pub fn applying(&self, [red, green, blue]: [f64; 3]) -> [f64; 3] {
        let value = &self.0;
        [
            value[0] * red + value[1] * green + value[2] * blue,
            value[3] * red + value[4] * green + value[5] * blue,
            value[6] * red + value[7] * green + value[8] * blue,
        ]
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum VisualAccessibilityEffect {
    None,
    ColorMatrix(LinearRgbMatrix3x3),
    /// Standard deviation in points.
    GaussianBlur {
        standard_deviation: f64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VisualAccessibilitySimulation {
    pub mode: VisualAccessibilityMode,
    pub color_severity: VisualAccessibilityLevel,
    pub blur_intensity: VisualAccessibilityLevel,
}

impl VisualAccessibilitySimulation {
    pub const MAXIMUM_BLUR_STANDARD_DEVIATION: f64 = 5.0;

    pub fn new(mode: VisualAccessibilityMode) -> Self {
        Self::with_level(mode, None)
    }

    /// One level for the mode at hand: severity for color vision, intensity for blur.
    pub fn with_level(mode: VisualAccessibilityMode, level: Option<VisualAccessibilityLevel>) -> Self {
        let severity = level.filter(|_| mode.is_color_vision_simulation());
        let intensity = level.filter(|_| mode == VisualAccessibilityMode::Blurred);
        Self {
            mode,
            color_severity: severity.unwrap_or(VisualAccessibilityLevel::TEN),
            blur_intensity: intensity.unwrap_or(VisualAccessibilityLevel::FIVE),
        }
    }

    pub fn resolved_effect(&self) -> VisualAccessibilityEffect {
        use VisualAccessibilityEffect as Effect;
        let color = |table: &[[f64; 9]; 11]| match self.color_severity {
            VisualAccessibilityLevel::ZERO => Effect::None,
            level => Effect::ColorMatrix(LinearRgbMatrix3x3(table[usize::from(level.value())])),
        };
        match self.mode {
            VisualAccessibilityMode::Normal => Effect::None,
            VisualAccessibilityMode::Blurred => match self.blur_intensity {
                VisualAccessibilityLevel::ZERO => Effect::None,
                level => Effect::GaussianBlur {
                    standard_deviation: f64::from(level.value()) / 10.0 * Self::MAXIMUM_BLUR_STANDARD_DEVIATION,
                },
            },
            VisualAccessibilityMode::Protan => color(&PROTAN),
            VisualAccessibilityMode::Deutan => color(&DEUTAN),
            VisualAccessibilityMode::Tritan => color(&TRITAN),
            VisualAccessibilityMode::Grayscale => Effect::ColorMatrix(LinearRgbMatrix3x3::GRAYSCALE),
        }
    }
}

impl VisualAccessibilityEffect {
    /// A PNG as this effect shows it: the same size, blurred with clamped edges or multiplied by the
    /// matrix in linear RGB.
    pub fn applying_to_png(&self, png: &[u8], pixels_per_point: f64) -> Result<Vec<u8>, TrailClientError> {
        if *self == Self::None {
            return Ok(png.to_vec());
        }
        let mut image = decode_png(png)?;
        match self {
            Self::None => {}
            Self::GaussianBlur { standard_deviation } => {
                let sigma = (standard_deviation * pixels_per_point) as f32;
                image = image::imageops::blur(&image, sigma);
            }
            Self::ColorMatrix(matrix) => apply_matrix(&mut image, matrix),
        }
        encode(image, ScreenImageFormat::Png, 1.0).map_err(|_| {
            TrailClientError::new(TrailClientErrorCode::Internal, "The vision simulation could not be rendered.")
        })
    }
}

fn apply_matrix(image: &mut RgbaImage, matrix: &LinearRgbMatrix3x3) {
    let linear: Vec<f64> = (0..=u8::MAX).map(|value| decode_srgb(f64::from(value) / 255.0)).collect();
    for pixel in image.pixels_mut() {
        let [red, green, blue, alpha] = pixel.0;
        let output = matrix.applying([linear[usize::from(red)], linear[usize::from(green)], linear[usize::from(blue)]]);
        let [red, green, blue] = output.map(|value| (encode_srgb(value.clamp(0.0, 1.0)) * 255.0).round() as u8);
        pixel.0 = [red, green, blue, alpha];
    }
}

fn decode_srgb(value: f64) -> f64 {
    if value <= 0.04045 { value / 12.92 } else { ((value + 0.055) / 1.055).powf(2.4) }
}

fn encode_srgb(value: f64) -> f64 {
    if value <= 0.003_130_8 { value * 12.92 } else { 1.055 * value.powf(1.0 / 2.4) - 0.055 }
}
