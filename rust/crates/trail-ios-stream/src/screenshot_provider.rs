//! Session-scoped screenshots from the same SimulatorKit display surface the live mirror uses.
//! The connection stays open until the Session's teardown, so repeated screenshots pay only the
//! surface copy and the lossless PNG encode. Between screenshots it costs nothing: no frame is
//! delivered to it.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{LiveScreenFrame, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::native::BGRA;
use crate::stream::{
    CallbackQueue, IosSimulatorFramebuffer, IosSimulatorFramebufferReader, IosSimulatorFramebufferReading,
    IosSimulatorFramebufferSource, media_queue,
};

const MAXIMUM_RAW_BYTES: usize = 128 * 1_024 * 1_024;

#[async_trait]
pub trait IosSimulatorScreenshotCapturing: Send + Sync {
    /// Opens and keeps the framebuffer connection for this Session generation.
    async fn prepare(&self) -> TrailResult<()>;
    async fn capture(&self, geometry_seed: ScreenGeometry) -> TrailResult<PlatformScreenshot>;
    async fn live_frame(&self, geometry: ScreenGeometry) -> TrailResult<LiveScreenFrame> {
        let _ = geometry;
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No live display is available."))
    }
    async fn shutdown(&self);
}

struct Inner {
    reader: Arc<dyn IosSimulatorFramebufferReading>,
    /// Changes only on the work queue.
    closed: AtomicBool,
}

pub struct IosSimulatorScreenshotProvider {
    work_queue: CallbackQueue,
    inner: Arc<Inner>,
}

fn closed_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator screenshot source is closed.")
}

impl IosSimulatorScreenshotProvider {
    pub fn new(device_udid: &str) -> Self {
        let queue = media_queue(&format!("dev.trail.ios-simulator.screenshot.{device_udid}"));
        let reader = Arc::new(IosSimulatorFramebufferReader::new(device_udid, queue.clone()));
        Self::with_reader(queue, reader)
    }

    pub fn with_reader(work_queue: CallbackQueue, reader: Arc<dyn IosSimulatorFramebufferReading>) -> Self {
        Self { work_queue, inner: Arc::new(Inner { reader, closed: AtomicBool::new(false) }) }
    }

    /// A multi-panel seed names the lit panel by its native shape; any other reads the largest
    /// display.
    async fn with_frame<T: Send + 'static>(
        &self,
        geometry_seed: ScreenGeometry,
        read: impl FnOnce(&IosSimulatorFramebuffer, &ScreenGeometry) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<T> {
        let panel =
            geometry_seed.display.filter(|display| display.is_foldable()).map(|display| display.native_pixel_size);
        self.perform(move |inner| read(&inner.reader.read(panel)?, &geometry_seed)).await
    }

    /// Runs `operation` on the work queue. A caller that stops waiting leaves at once, even while
    /// the queue is blocked.
    async fn perform<T: Send + 'static>(
        &self,
        operation: impl FnOnce(&Inner) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<T> {
        let (sender, receiver) = oneshot::channel();
        let inner = self.inner.clone();
        self.work_queue.exec_async(move || {
            if !sender.is_closed() {
                let result = if inner.closed.load(Ordering::Acquire) { Err(closed_error()) } else { operation(&inner) };
                // A caller that stopped waiting dropped the other end.
                let _ = sender.send(result);
            }
        });
        receiver.await.unwrap_or_else(|_| {
            Err(TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator screenshot operation was cancelled."))
        })
    }
}

#[async_trait]
impl IosSimulatorScreenshotCapturing for IosSimulatorScreenshotProvider {
    async fn prepare(&self) -> TrailResult<()> {
        self.perform(|inner| inner.reader.read(None).map(drop)).await
    }

    async fn capture(&self, geometry_seed: ScreenGeometry) -> TrailResult<PlatformScreenshot> {
        self.with_frame(geometry_seed, |frame, seed| IosSimulatorScreenshotPngEncoder.encode(frame, seed)).await
    }

    async fn live_frame(&self, geometry: ScreenGeometry) -> TrailResult<LiveScreenFrame> {
        self.with_frame(geometry, |frame, seed| {
            let turns = IosSimulatorScreenshotPngEncoder::upright_quarter_turns(frame, seed);
            let pixels = copy_pixels(frame)?.rotated(turns);
            let (width, height, rgba) = rgba_pixels(pixels)?;
            Ok(LiveScreenFrame { width, height, rgba })
        })
        .await
    }

    async fn shutdown(&self) {
        let (sender, receiver) = oneshot::channel();
        let inner = self.inner.clone();
        self.work_queue.exec_async(move || {
            inner.closed.store(true, Ordering::Release);
            inner.reader.close();
            // Nobody waiting means nobody to tell.
            let _ = sender.send(());
        });
        // The queue runs every block it was given, so the sender is never dropped unused.
        let _ = receiver.await;
    }
}

/// Raw BGRA pixels, rows tightly packed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Pixels {
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) bytes: Vec<u8>,
}

impl Pixels {
    /// Turned clockwise by `turns` quarter turns.
    pub(crate) fn rotated(self, turns: i64) -> Self {
        let turns = turns.rem_euclid(4);
        if turns == 0 {
            return self;
        }
        let (width, height) = if turns % 2 == 1 { (self.height, self.width) } else { (self.width, self.height) };
        let mut bytes = vec![0; self.bytes.len()];
        for (y, row) in bytes.chunks_exact_mut(width * 4).enumerate() {
            for (x, pixel) in row.chunks_exact_mut(4).enumerate() {
                let (source_x, source_y) = match turns {
                    1 => (y, self.height - 1 - x),
                    2 => (self.width - 1 - x, self.height - 1 - y),
                    _ => (self.width - 1 - y, x),
                };
                let offset = (source_y * self.width + source_x) * 4;
                pixel.copy_from_slice(&self.bytes[offset..offset + 4]);
            }
        }
        Self { width, height, bytes }
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct IosSimulatorScreenshotPngEncoder;

impl IosSimulatorScreenshotPngEncoder {
    pub fn encode(
        &self,
        frame: &IosSimulatorFramebuffer,
        geometry_seed: &ScreenGeometry,
    ) -> TrailResult<PlatformScreenshot> {
        let pixels = copy_pixels(frame)?;
        let turns = Self::upright_quarter_turns(frame, geometry_seed);
        let png = encode_png(pixels.rotated(turns))?;
        let geometry = if turns == 0 { geometry_for(frame, geometry_seed)? } else { *geometry_seed };
        let digest: String = Sha256::digest(&png).iter().map(|byte| format!("{byte:02x}")).collect();
        PlatformScreenshot::new(png, geometry, digest)
    }

    /// A panel's frame is usually laid out upright already; one in the panel's native shape is
    /// turned by the display's `content_rotation`. Only a quarter turn is visible in the shape,
    /// so a frame of the upright shape is taken as upright.
    pub fn upright_quarter_turns(frame: &IosSimulatorFramebuffer, seed: &ScreenGeometry) -> i64 {
        let (Some(display), Some(upright)) = (seed.display, seed.pixel_size) else { return 0 };
        if display.content_rotation % 2 != 1 {
            return 0;
        }
        let tolerance = IosSimulatorFramebufferSource::PANEL_SIZE_TOLERANCE;
        let is_upright = (frame.width as i64 - upright.width).abs() <= tolerance
            && (frame.height as i64 - upright.height).abs() <= tolerance;
        if is_upright { 0 } else { display.content_rotation }
    }
}

fn copy_pixels(frame: &IosSimulatorFramebuffer) -> TrailResult<Pixels> {
    let surface = &frame.surface;
    if frame.width == 0 || frame.height == 0 || surface.pixel_format() != BGRA || surface.bytes_per_element() != 4 {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator screenshot surface is not BGRA8888.",
        ));
    }
    let row = frame.width.checked_mul(4).ok_or_else(|| {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, "The iOS Simulator screenshot row size overflowed.")
    })?;
    let unbounded = || {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator screenshot surface exceeds the bounded pixel payload.",
        )
    };
    let length = row
        .checked_mul(frame.height)
        .filter(|length| *length <= MAXIMUM_RAW_BYTES && surface.bytes_per_row() >= row)
        .ok_or_else(unbounded)?;
    let bytes = surface
        .read(|source, stride| {
            let mut bytes = Vec::with_capacity(length);
            for line in source.chunks(stride).take(frame.height) {
                bytes.extend_from_slice(&line[..row]);
            }
            bytes
        })
        .ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator screenshot surface could not be locked.",
            )
            .retryable(true)
        })?;
    if bytes.len() != length {
        return Err(unbounded());
    }
    Ok(Pixels { width: frame.width, height: frame.height, bytes })
}

/// The same conversion from premultiplied BGRA for live frames and PNG screenshots.
fn rgba_pixels(pixels: Pixels) -> TrailResult<(u32, u32, Vec<u8>)> {
    let Pixels { width, height, mut bytes } = pixels;
    for pixel in bytes.chunks_exact_mut(4) {
        pixel.swap(0, 2);
        let alpha = u16::from(pixel[3]);
        if alpha != 0 && alpha != 255 {
            for channel in &mut pixel[..3] {
                *channel = ((u16::from(*channel) * 255 + alpha / 2) / alpha).min(255) as u8;
            }
        }
    }
    let (Ok(width), Ok(height)) = (u32::try_from(width), u32::try_from(height)) else {
        return Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator screenshot image could not be materialized.",
        ));
    };
    Ok((width, height, bytes))
}

fn encode_png(pixels: Pixels) -> TrailResult<Vec<u8>> {
    let (width, height, bytes) = rgba_pixels(pixels)?;
    let mut output = Vec::new();
    let mut encoder = png::Encoder::new(&mut output, width, height);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_source_srgb(png::SrgbRenderingIntent::Perceptual);
    let failed = |_| {
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator screenshot PNG could not be finalized.",
        )
    };
    let mut writer = encoder.write_header().map_err(failed)?;
    writer.write_image_data(&bytes).map_err(failed)?;
    writer.finish().map_err(failed)?;
    Ok(output)
}

fn geometry_for(frame: &IosSimulatorFramebuffer, seed: &ScreenGeometry) -> TrailResult<ScreenGeometry> {
    let (width, height) = (frame.width as i64, frame.height as i64);
    if seed.pixel_size.is_some_and(|size| size.width == width && size.height == height) {
        return Ok(*seed);
    }
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, frame.width as f64 / seed.scale, frame.height as f64 / seed.scale)?,
        Some(ScreenPixelSize::new(width, height)?),
        seed.scale,
        // A changed surface proves visual orientation, but not which physical side is up.
        None,
        None,
        None,
    )
}

#[cfg(test)]
mod tests;
