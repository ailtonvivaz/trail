//! The bounded visual-observation sample used when the scrcpy video channel does not expose decoded
//! pixels, taken from an adb screenshot.

use std::io::Cursor;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{PlatformScreenshot, ScreenGeometry, screen_output_limits, visual_observation_limits};

use crate::shared::AndroidScreenStreamVisualFrame;

/// Takes one screenshot of a device, with the geometry it was taken at.
#[async_trait]
pub trait AndroidVisualScreenshotCapturing: Send + Sync {
    async fn capture(
        &self,
        adb_path: &std::path::Path,
        serial: &str,
        runner_geometry: ScreenGeometry,
        timeout: Duration,
    ) -> TrailResult<PlatformScreenshot>;
}

/// Decoding materializes four bytes per pixel: bounded apart from the compressed payload.
const MAXIMUM_DECODED_PIXEL_COUNT: usize = screen_output_limits::MAXIMUM_SCREENSHOT_BYTES / 4;

pub struct AndroidScreenshotVisualSampler {
    capturer: Arc<dyn AndroidVisualScreenshotCapturing>,
    capture_in_flight: AtomicBool,
}

impl AndroidScreenshotVisualSampler {
    pub fn new(capturer: Arc<dyn AndroidVisualScreenshotCapturing>) -> Self {
        Self { capturer, capture_in_flight: AtomicBool::new(false) }
    }

    /// Captures and samples exactly one frame. A second overlapping request is rejected instead of
    /// queueing stale screenshots; the source is responsible for coalescing visual requests.
    pub async fn sample(
        &self,
        adb_path: PathBuf,
        serial: String,
        geometry: ScreenGeometry,
        captured_at_monotonic_nanoseconds: u64,
        timeout: Duration,
    ) -> TrailResult<AndroidScreenStreamVisualFrame> {
        if self.capture_in_flight.swap(true, Ordering::SeqCst) {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "An Android screenshot visual sample is already in flight.",
            ));
        }
        let _release = OnDrop::new(|| self.capture_in_flight.store(false, Ordering::SeqCst));
        let screenshot = self.capturer.capture(&adb_path, &serial, geometry, timeout).await?;
        let luma = decode_luma(&screenshot.png, &screenshot.geometry)?;
        Ok(AndroidScreenStreamVisualFrame { captured_at_monotonic_nanoseconds, geometry: screenshot.geometry, luma })
    }
}

fn invalid_png(reason: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::ProtocolMismatch,
        "The Android screenshot could not produce a bounded visual sample.",
    )
    .retryable(true)
    .detail("operation", "android-visual-sample")
    .detail("reason", reason)
}

fn decode_luma(png: &[u8], expected: &ScreenGeometry) -> TrailResult<Vec<u8>> {
    let mut decoder = png::Decoder::new(Cursor::new(png));
    // Palette, low bit depths and 16 bits all become 8-bit channels.
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    let mut reader = decoder.read_info().map_err(|_| invalid_png("png_decode_failed"))?;
    let (width, height) = (reader.info().width as usize, reader.info().height as usize);
    // Checked before the pixels are allocated.
    let fits = expected.pixel_size.is_some_and(|size| {
        usize::try_from(size.width).is_ok_and(|w| w == width)
            && usize::try_from(size.height).is_ok_and(|h| h == height)
    });
    if !fits || width == 0 || height == 0 || width > MAXIMUM_DECODED_PIXEL_COUNT / height {
        return Err(invalid_png("png_decoded_geometry_invalid"));
    }
    let mut pixels = vec![0; reader.output_buffer_size()];
    let frame = reader.next_frame(&mut pixels).map_err(|_| invalid_png("png_decode_failed"))?;
    let channels = frame.color_type.samples();
    if frame.buffer_size() != width * height * channels {
        return Err(invalid_png("png_decoded_storage_invalid"));
    }

    let sample_width = visual_observation_limits::SAMPLE_WIDTH;
    let sample_height = visual_observation_limits::SAMPLE_HEIGHT;
    let mut output = vec![0; visual_observation_limits::SAMPLE_BYTE_COUNT];
    for sample_y in 0..sample_height {
        let source_y = (height - 1).min(((sample_y * 2 + 1) * height) / (sample_height * 2));
        for sample_x in 0..sample_width {
            let source_x = (width - 1).min(((sample_x * 2 + 1) * width) / (sample_width * 2));
            let pixel = &pixels[(source_y * width + source_x) * channels..][..channels];
            // Gray and gray-alpha carry one value for the three colors.
            let (red, green, blue) =
                if channels < 3 { (pixel[0], pixel[0], pixel[0]) } else { (pixel[0], pixel[1], pixel[2]) };
            output[sample_y * sample_width + sample_x] =
                ((54 * u16::from(red) + 183 * u16::from(green) + 19 * u16::from(blue)) >> 8) as u8;
        }
    }
    Ok(output)
}
