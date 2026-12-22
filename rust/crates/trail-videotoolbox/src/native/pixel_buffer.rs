use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicBool, Ordering};

use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferPool,
    CVPixelBufferUnlockBaseAddress, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA,
};
use trail_android_stream::{H264Picture, h264_picture_failure};
use trail_base::TrailResult;

/// IOSurface-backed BGRA buffers of one size. A buffer goes back to the pool once nobody holds it,
/// the encoder included.
pub(crate) struct PixelBufferPool(CFRetained<CVPixelBufferPool>);

// SAFETY: CoreVideo pools may be used from any thread.
unsafe impl Send for PixelBufferPool {}

impl PixelBufferPool {
    pub(crate) fn new(width: usize, height: usize) -> Result<Self, i32> {
        // SAFETY: constant strings the framework exports for the life of the process.
        let keys: [&CFString; 4] = unsafe {
            [
                kCVPixelBufferPixelFormatTypeKey,
                kCVPixelBufferWidthKey,
                kCVPixelBufferHeightKey,
                kCVPixelBufferIOSurfacePropertiesKey,
            ]
        };
        let format = CFNumber::new_i64(kCVPixelFormatType_32BGRA.into());
        let width = CFNumber::new_i64(width as i64);
        let height = CFNumber::new_i64(height as i64);
        let surface = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
        let values: [&CFType; 4] = [&format, &width, &height, surface.as_opaque()];
        let attributes = CFDictionary::<CFString, CFType>::from_slices(&keys, &values);
        let mut pool: *mut CVPixelBufferPool = ptr::null_mut();
        // SAFETY: the attributes hold numbers and a dictionary as the keys ask, and the out pointer is
        // a live local.
        let status =
            unsafe { CVPixelBufferPool::create(None, None, Some(attributes.as_opaque()), NonNull::from(&mut pool)) };
        match NonNull::new(pool) {
            // SAFETY: a successful creation hands over one reference to the new pool.
            Some(pool) if status == 0 => Ok(Self(unsafe { CFRetained::from_raw(pool) })),
            _ => Err(status),
        }
    }

    pub(crate) fn buffer(&self) -> Result<PixelBuffer, i32> {
        let mut buffer: *mut CVPixelBuffer = ptr::null_mut();
        // SAFETY: the pool is alive and the out pointer is a live local.
        let status = unsafe { CVPixelBufferPool::create_pixel_buffer(None, &self.0, NonNull::from(&mut buffer)) };
        match NonNull::new(buffer) {
            // SAFETY: a successful creation hands over one reference to the buffer.
            Some(buffer) if status == 0 => {
                Ok(PixelBuffer { buffer: unsafe { CFRetained::from_raw(buffer) }, submitted: AtomicBool::new(false) })
            }
            _ => Err(status),
        }
    }
}

/// A packed BGRA buffer this value alone writes, and nobody writes once it was submitted.
pub(crate) struct PixelBuffer {
    buffer: CFRetained<CVPixelBuffer>,
    submitted: AtomicBool,
}

// SAFETY: retaining, releasing and locking a pixel buffer are thread safe, and its bytes are written
// only through `&mut self` before it is submitted.
unsafe impl Send for PixelBuffer {}
// SAFETY: through `&self` the bytes are only read.
unsafe impl Sync for PixelBuffer {}

impl PixelBuffer {
    /// Seals the buffer against writes, for the encoder to read it.
    pub(super) fn submit(&self) -> &CVPixelBuffer {
        self.submitted.store(true, Ordering::Release);
        &self.buffer
    }

    /// Runs `body` with the rows' address, their total length and their stride, locked.
    fn locked(&self, flags: CVPixelBufferLockFlags, body: impl FnOnce(NonNull<u8>, usize, usize)) -> TrailResult<()> {
        // SAFETY: the buffer is alive, and it is unlocked below with the same flags.
        let status = unsafe { CVPixelBufferLockBaseAddress(&self.buffer, flags) };
        if status != 0 {
            return Err(h264_picture_failure("pixel_buffer_base_unavailable", status));
        }
        let _unlock = Unlock(&self.buffer, flags);
        let Some(base) = NonNull::new(CVPixelBufferGetBaseAddress(&self.buffer).cast::<u8>()) else {
            return Err(h264_picture_failure("pixel_buffer_base_unavailable", 0));
        };
        let stride = CVPixelBufferGetBytesPerRow(&self.buffer);
        body(base, stride * CVPixelBufferGetHeight(&self.buffer), stride);
        Ok(())
    }
}

/// Unlocks on the way out, a panic in the body included.
struct Unlock<'a>(&'a CVPixelBuffer, CVPixelBufferLockFlags);

impl Drop for Unlock<'_> {
    fn drop(&mut self) {
        // SAFETY: paired with the successful lock that made this guard.
        unsafe { CVPixelBufferUnlockBaseAddress(self.0, self.1) };
    }
}

impl H264Picture for PixelBuffer {
    fn width(&self) -> usize {
        CVPixelBufferGetWidth(&self.buffer)
    }

    fn height(&self) -> usize {
        CVPixelBufferGetHeight(&self.buffer)
    }

    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()> {
        if self.submitted.load(Ordering::Acquire) {
            return Err(h264_picture_failure("pixel_buffer_already_submitted", 0));
        }
        self.locked(CVPixelBufferLockFlags::empty(), |base, length, stride| {
            // SAFETY: a locked packed buffer is `stride × height` bytes from its base, `&mut self` is
            // the only way to them and the encoder has not been handed the buffer.
            fill(unsafe { std::slice::from_raw_parts_mut(base.as_ptr(), length) }, stride);
        })
    }

    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()> {
        self.locked(CVPixelBufferLockFlags::ReadOnly, |base, length, stride| {
            // SAFETY: a locked packed buffer is `stride × height` bytes from its base, and while
            // `&self` is borrowed nothing writes them.
            look(unsafe { std::slice::from_raw_parts(base.as_ptr(), length) }, stride);
        })
    }
}
