//! The pictures the encoders lend: BGRA in plain memory, reused from frame to frame.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use trail_android_stream::{H264Picture, h264_picture_failure};
use trail_base::TrailResult;

use crate::color::Bgra;

/// One picture encodes while the next is filled and the last one waits for a key frame request.
const KEPT_PICTURES: usize = 3;

/// The memory of pictures that were given back.
#[derive(Default)]
pub(crate) struct PicturePool(Mutex<Vec<Vec<u8>>>);

impl PicturePool {
    /// A picture whose content is whatever its memory held.
    pub(crate) fn picture(self: &Arc<Self>, width: usize, height: usize) -> MemoryPicture {
        let kept = self.0.lock().unwrap_or_else(PoisonError::into_inner).pop();
        let mut bytes = kept.unwrap_or_default();
        bytes.resize(width * 4 * height, 0);
        let pixels = Arc::new(Pixels { bytes, width, height, pool: self.clone() });
        MemoryPicture { pixels, submitted: AtomicBool::new(false) }
    }

    /// A picture `fill` writes whole, for a caller that encodes on its own thread.
    pub(crate) fn filled(self: &Arc<Self>, width: usize, height: usize, fill: impl FnOnce(&mut [u8])) -> Pixels {
        let kept = self.0.lock().unwrap_or_else(PoisonError::into_inner).pop();
        let mut bytes = kept.unwrap_or_default();
        bytes.resize(width * 4 * height, 0);
        fill(&mut bytes);
        Pixels { bytes, width, height, pool: self.clone() }
    }
}

/// The pixels, shared with the encoder's thread while it reads them.
pub(crate) struct Pixels {
    bytes: Vec<u8>,
    width: usize,
    height: usize,
    pool: Arc<PicturePool>,
}

impl Pixels {
    /// The part an encoder takes: without an odd last column or row.
    pub(crate) fn even_part(&self) -> Bgra<'_> {
        Bgra { bytes: &self.bytes, stride: self.width * 4, width: self.width & !1, height: self.height & !1 }
    }
}

impl Drop for Pixels {
    fn drop(&mut self) {
        let mut kept = self.pool.0.lock().unwrap_or_else(PoisonError::into_inner);
        if kept.len() < KEPT_PICTURES {
            kept.push(std::mem::take(&mut self.bytes));
        }
    }
}

pub(crate) struct MemoryPicture {
    pixels: Arc<Pixels>,
    submitted: AtomicBool,
}

impl MemoryPicture {
    pub(crate) fn has_size(&self, width: usize, height: usize) -> bool {
        (self.pixels.width, self.pixels.height) == (width, height)
    }

    /// The pixels for the encoder; the picture takes no more writes.
    pub(crate) fn submit(&self) -> Arc<Pixels> {
        self.submitted.store(true, Ordering::Relaxed);
        self.pixels.clone()
    }
}

impl H264Picture for MemoryPicture {
    fn width(&self) -> usize {
        self.pixels.width
    }

    fn height(&self) -> usize {
        self.pixels.height
    }

    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()> {
        let pixels = Arc::get_mut(&mut self.pixels).filter(|_| !self.submitted.load(Ordering::Relaxed));
        let Some(pixels) = pixels else { return Err(h264_picture_failure("pixel_buffer_already_submitted", 0)) };
        let stride = pixels.width * 4;
        fill(&mut pixels.bytes, stride);
        Ok(())
    }

    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()> {
        look(&self.pixels.bytes, self.pixels.width * 4);
        Ok(())
    }
}
