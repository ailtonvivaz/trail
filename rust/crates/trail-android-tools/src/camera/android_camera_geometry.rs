//! Where a source lands in the camera canvas, and the PNGs Trail composes from that geometry.

use std::io::{Cursor, Read};
use std::path::Path;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{CameraFrameRect, CameraSourceFit};

static LOG: Logger = Logger::new(Area::Android, "camera");

const SIGNATURE: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];
const MAXIMUM_INPUT_BYTES: u64 = 64 * 1024 * 1024;
const MAXIMUM_DECODED_PIXELS: i64 = 32 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidCameraBackground {
    Black,
    White,
}

impl AndroidCameraBackground {
    pub fn component(self) -> u8 {
        match self {
            Self::Black => 0,
            Self::White => 255,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidCameraCanvas {
    pub width: i64,
    pub height: i64,
    pub background: AndroidCameraBackground,
}

impl AndroidCameraCanvas {
    pub const EMULATOR_DEFAULT: Self = Self { width: 640, height: 480, background: AndroidCameraBackground::White };
    pub const VISIBLE_WIDTH_RATIO: f64 = 0.5625;

    pub fn safe_area(&self) -> CameraFrameRect {
        CameraFrameRect {
            x: 0,
            y: 0,
            width: (self.width as f64 * Self::VISIBLE_WIDTH_RATIO).floor() as i64,
            height: self.height,
        }
    }
}

/// Where a source lands in the camera canvas: scaled by `fit` against the safe area, centered in
/// it, and which source pixel the top-left of the drawn area samples. Pure rect math behind
/// [`AndroidCameraPng::compose`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidCameraComposeLayout {
    pub scale: f64,
    pub draw_width: i64,
    pub draw_height: i64,
    pub offset_x: i64,
    pub offset_y: i64,
    pub sample_x: f64,
    pub sample_y: f64,
}

impl AndroidCameraComposeLayout {
    pub fn new(source_width: i64, source_height: i64, canvas: AndroidCameraCanvas, fit: CameraSourceFit) -> Self {
        let safe_area = canvas.safe_area();
        let horizontal = safe_area.width as f64 / source_width as f64;
        let vertical = safe_area.height as f64 / source_height as f64;
        let scale = match fit {
            CameraSourceFit::Contain => horizontal.min(vertical),
            CameraSourceFit::Cover => horizontal.max(vertical),
        };
        let draw_width = safe_area.width.min(((source_width as f64 * scale).floor() as i64).max(1));
        let draw_height = safe_area.height.min(((source_height as f64 * scale).floor() as i64).max(1));
        Self {
            scale,
            draw_width,
            draw_height,
            offset_x: safe_area.x + (safe_area.width - draw_width) / 2,
            offset_y: safe_area.y + (safe_area.height - draw_height) / 2,
            sample_x: ((source_width as f64 - draw_width as f64 / scale) / 2.0).max(0.0),
            sample_y: ((source_height as f64 - draw_height as f64 / scale) / 2.0).max(0.0),
        }
    }
}

/// The size a preview thumbnail takes: every `step`-th source pixel, rounded up. `None` when the
/// source already fits `max_width` (the thumbnail is the source itself).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidCameraThumbnailLayout {
    pub step: i64,
    pub width: i64,
    pub height: i64,
}

impl AndroidCameraThumbnailLayout {
    pub fn new(source_width: i64, source_height: i64, max_width: i64) -> Option<Self> {
        if max_width >= source_width || max_width <= 0 {
            return None;
        }
        let rounded_up = |value: i64, divisor: i64| (value + divisor - 1) / divisor;
        let step = rounded_up(source_width, max_width);
        Some(Self { step, width: rounded_up(source_width, step), height: rounded_up(source_height, step) })
    }
}

/// Decoded RGBA pixels, row by row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidCameraImage {
    pub width: i64,
    pub height: i64,
    pub pixels: Vec<[u8; 4]>,
}

impl AndroidCameraImage {
    fn at(&self, x: i64, y: i64) -> [u8; 4] {
        self.pixels[(y * self.width + x) as usize]
    }
}

pub struct AndroidCameraPng;

impl AndroidCameraPng {
    /// The bytes of a PNG file within the size bound.
    pub fn read_source(path: &Path) -> TrailResult<Vec<u8>> {
        let shown = path.to_string_lossy();
        let unreadable = |error: std::io::Error| {
            LOG.debug("Android Camera image source is unreadable", &[("error", LogValue::private(&error))]);
            invalid_source(Some(&shown), "source_file_invalid")
        };
        let file = std::fs::File::open(path).map_err(unreadable)?;
        let metadata = file.metadata().map_err(unreadable)?;
        if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAXIMUM_INPUT_BYTES {
            return Err(invalid_source(Some(&shown), "source_file_invalid"));
        }
        let mut data = Vec::new();
        file.take(MAXIMUM_INPUT_BYTES + 1).read_to_end(&mut data).map_err(unreadable)?;
        if data.len() as u64 > MAXIMUM_INPUT_BYTES {
            return Err(invalid_source(Some(&shown), "source_file_invalid"));
        }
        if !data.starts_with(&SIGNATURE) {
            return Err(invalid_source(Some(&shown), "source_is_not_png"));
        }
        Ok(data)
    }

    /// A cheap, bounded look at the IHDR chunk: width and height.
    pub fn dimensions(data: &[u8]) -> Option<(i64, i64)> {
        if data.len() < 33 || !data.starts_with(&SIGNATURE) || data[8..12] != [0, 0, 0, 13] || &data[12..16] != b"IHDR"
        {
            return None;
        }
        let big_endian = |bytes: &[u8]| bytes.iter().fold(0_i64, |value, byte| (value << 8) | i64::from(*byte));
        let (width, height) = (big_endian(&data[16..20]), big_endian(&data[20..24]));
        (width > 0 && height > 0 && width <= MAXIMUM_DECODED_PIXELS / height).then_some((width, height))
    }

    /// Fully validates the PNG stream and its decoded pixel bounds.
    ///
    /// [`dimensions`](Self::dimensions) only inspects the IHDR. Callers that return unmodified
    /// source bytes across a trust boundary must use this method first.
    pub fn validated_dimensions(data: &[u8]) -> TrailResult<(i64, i64)> {
        let decoded = Self::decode(data)?;
        Ok((decoded.width, decoded.height))
    }

    pub fn compose(input: &[u8], canvas: AndroidCameraCanvas, fit: CameraSourceFit) -> TrailResult<Vec<u8>> {
        let source = Self::decode(input)?;
        let layout = AndroidCameraComposeLayout::new(source.width, source.height, canvas, fit);
        let level = canvas.background.component();
        let mut output = vec![[level, level, level, u8::MAX]; (canvas.width * canvas.height) as usize];
        for y in 0..layout.draw_height {
            let source_y = (source.height - 1).min((layout.sample_y + y as f64 / layout.scale).floor() as i64);
            for x in 0..layout.draw_width {
                let source_x = (source.width - 1).min((layout.sample_x + x as f64 / layout.scale).floor() as i64);
                let [red, green, blue, _] = source.at(source_x, source_y);
                output[((layout.offset_y + y) * canvas.width + layout.offset_x + x) as usize] =
                    [red, green, blue, u8::MAX];
            }
        }
        Self::encode(&output, canvas.width, canvas.height)
    }

    /// A canvas filled with its background.
    pub fn solid(canvas: AndroidCameraCanvas) -> TrailResult<Vec<u8>> {
        let level = canvas.background.component();
        let pixels = vec![[level, level, level, u8::MAX]; (canvas.width * canvas.height) as usize];
        Self::encode(&pixels, canvas.width, canvas.height)
    }

    pub fn thumbnail(input: &[u8], max_width: i64) -> TrailResult<Vec<u8>> {
        let source = Self::decode(input)?;
        let Some(layout) = AndroidCameraThumbnailLayout::new(source.width, source.height, max_width) else {
            return Ok(input.to_vec());
        };
        let mut output = Vec::with_capacity((layout.width * layout.height) as usize);
        for y in 0..layout.height {
            for x in 0..layout.width {
                let source_x = (source.width - 1).min(x * layout.step);
                let source_y = (source.height - 1).min(y * layout.step);
                let [red, green, blue, _] = source.at(source_x, source_y);
                output.push([red, green, blue, u8::MAX]);
            }
        }
        Self::encode(&output, layout.width, layout.height)
    }

    pub fn pixel(data: &[u8], x: i64, y: i64) -> TrailResult<[u8; 4]> {
        let decoded = Self::decode(data)?;
        if x < 0 || y < 0 || x >= decoded.width || y >= decoded.height {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The requested Android Camera pixel is outside the PNG bounds.",
            ));
        }
        Ok(decoded.at(x, y))
    }

    pub fn decode(data: &[u8]) -> TrailResult<AndroidCameraImage> {
        let Some((width, height)) = Self::dimensions(data) else {
            return Err(invalid_source(None, "png_geometry_invalid"));
        };
        let failed = |error: png::DecodingError| {
            LOG.debug("Android Camera PNG did not decode", &[("error", LogValue::private(&error))]);
            invalid_source(None, "png_decode_failed")
        };
        let mut decoder = png::Decoder::new(Cursor::new(data));
        decoder.set_transformations(png::Transformations::normalize_to_color8());
        let mut reader = decoder.read_info().map_err(failed)?;
        if (i64::from(reader.info().width), i64::from(reader.info().height)) != (width, height) {
            return Err(invalid_source(None, "png_geometry_invalid"));
        }
        let mut buffer = vec![0; reader.output_buffer_size()];
        let info = reader.next_frame(&mut buffer).map_err(failed)?;
        if (i64::from(info.width), i64::from(info.height)) != (width, height) {
            return Err(invalid_source(None, "png_geometry_invalid"));
        }
        let samples = info.color_type.samples();
        let pixels: Vec<[u8; 4]> = buffer[..info.buffer_size()]
            .chunks_exact(samples)
            .filter_map(|pixel| match *pixel {
                [gray] => Some([gray, gray, gray, u8::MAX]),
                [gray, alpha] => Some([gray, gray, gray, alpha]),
                [red, green, blue] => Some([red, green, blue, u8::MAX]),
                [red, green, blue, alpha] => Some([red, green, blue, alpha]),
                _ => None,
            })
            .collect();
        if pixels.len() as i64 != width * height {
            return Err(invalid_source(None, "png_storage_invalid"));
        }
        Ok(AndroidCameraImage { width, height, pixels })
    }

    fn encode(pixels: &[[u8; 4]], width: i64, height: i64) -> TrailResult<Vec<u8>> {
        let failed = |error: png::EncodingError| {
            TrailError::new(TrailErrorCode::Internal, "The Android Camera PNG could not be encoded.")
                .detail("cause", error.to_string())
        };
        let mut data = Vec::new();
        let mut encoder = png::Encoder::new(&mut data, width as u32, height as u32);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        // Source swaps are interactive and the canvas file is local: the fastest lossless level.
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().map_err(failed)?;
        writer.write_image_data(pixels.as_flattened()).map_err(failed)?;
        writer.finish().map_err(failed)?;
        Ok(data)
    }
}

fn invalid_source(path: Option<&str>, reason: &str) -> TrailError {
    let error =
        TrailError::new(TrailErrorCode::InvalidArgument, "The Android Camera image source is not a supported PNG.")
            .detail("reason", reason);
    match path {
        Some(path) => error.detail("path", path),
        None => error,
    }
}
