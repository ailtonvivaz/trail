//! Turns an Emulator host frame (RGB888 or RGBA8888, rows top-down) into an upright BGRA picture the
//! encoder takes, and samples the visual-observation luma from it.

use bytes::{Bytes, BytesMut};
use trail_android_control::AndroidEmulatorScreenPixelFormat;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::visual_observation_limits;

/// Keeps the previous picture's memory so a steady stream does not allocate per frame.
#[derive(Debug, Default)]
pub struct AndroidEmulatorFrameConverter {
    spare: Option<Bytes>,
}

impl AndroidEmulatorFrameConverter {
    /// The upright size of a `width`×`height` frame after `clockwise_turns`.
    pub fn upright_size(width: i64, height: i64, clockwise_turns: i64) -> (i64, i64) {
        if clockwise_turns % 2 == 0 { (width, height) } else { (height, width) }
    }

    /// Hands back a picture no one reads any more, to be overwritten.
    pub fn recycle(&mut self, picture: Bytes) {
        self.spare = Some(picture);
    }

    pub fn upright(
        &mut self,
        pixels: &[u8],
        format: AndroidEmulatorScreenPixelFormat,
        width: i64,
        height: i64,
        clockwise_turns: i64,
    ) -> TrailResult<Bytes> {
        let Some(bytes_per_pixel) = format.bytes_per_pixel().filter(|_| width > 0 && height > 0) else {
            return Err(failure("frame_format_unsupported"));
        };
        let (width, height) = (width as usize, height as usize);
        if pixels.len() < width * height * bytes_per_pixel {
            return Err(failure("frame_truncated"));
        }
        let turns = clockwise_turns.rem_euclid(4);
        let output_width = if turns % 2 == 0 { width } else { height };
        let size = width * height * 4;
        let mut output = self.spare.take().and_then(|spare| spare.try_into_mut().ok()).unwrap_or_default();
        output.resize(size, 0);
        write_bgra(&mut output, pixels, bytes_per_pixel, width, height, turns, output_width);
        Ok(output.freeze())
    }

    /// The bounded luma sample of an upright BGRA picture, with the same sampling and weights as
    /// the screenshot sampler so thresholds mean the same.
    pub fn luma(bgra: &[u8], width: i64, height: i64) -> TrailResult<Vec<u8>> {
        let (width, height) = (width.max(0) as usize, height.max(0) as usize);
        if width == 0 || height == 0 || bgra.len() < width * height * 4 {
            return Err(failure("pixel_buffer_base_unavailable"));
        }
        let sample_width = visual_observation_limits::SAMPLE_WIDTH;
        let sample_height = visual_observation_limits::SAMPLE_HEIGHT;
        let mut output = vec![0; visual_observation_limits::SAMPLE_BYTE_COUNT];
        for sample_y in 0..sample_height {
            let source_y = (height - 1).min(((sample_y * 2 + 1) * height) / (sample_height * 2));
            for sample_x in 0..sample_width {
                let source_x = (width - 1).min(((sample_x * 2 + 1) * width) / (sample_width * 2));
                let at = (source_y * width + source_x) * 4;
                let [blue, green, red] = [u16::from(bgra[at]), u16::from(bgra[at + 1]), u16::from(bgra[at + 2])];
                output[sample_y * sample_width + sample_x] = ((54 * red + 183 * green + 19 * blue) >> 8) as u8;
            }
        }
        Ok(output)
    }
}

/// Writes `source` (RGB or RGBA) as BGRA turned `turns` clockwise quarter turns. A turned alpha is
/// the source's; RGB has none and becomes opaque.
fn write_bgra(
    output: &mut BytesMut,
    source: &[u8],
    bytes_per_pixel: usize,
    width: usize,
    height: usize,
    turns: i64,
    output_width: usize,
) {
    for (y, row) in source.chunks_exact(width * bytes_per_pixel).take(height).enumerate() {
        for (x, pixel) in row.chunks_exact(bytes_per_pixel).enumerate() {
            let (to_x, to_y) = match turns {
                1 => (height - 1 - y, x),
                2 => (width - 1 - x, height - 1 - y),
                3 => (y, width - 1 - x),
                _ => (x, y),
            };
            let at = (to_y * output_width + to_x) * 4;
            let alpha = if bytes_per_pixel == 4 { pixel[3] } else { 255 };
            output[at..at + 4].copy_from_slice(&[pixel[2], pixel[1], pixel[0], alpha]);
        }
    }
}

fn failure(reason: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android Emulator frame could not be prepared for encoding.",
    )
    .retryable(true)
    .detail("operation", "android-emulator-frame-convert")
    .detail("reason", reason)
    .detail("status", "0")
}
