//! Drawing on a `CVPixelBuffer`.

use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_32BGRA,
};

use super::bitmap::Bitmap;

/// Runs `draw` on a bitmap over the pixels of a 32BGRA buffer; `None` when it is another format
/// or cannot be locked.
pub(crate) fn with_bgra_bitmap<T>(buffer: &CVPixelBuffer, draw: impl FnOnce(&Bitmap) -> T) -> Option<T> {
    if CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA {
        return None;
    }
    let flags = CVPixelBufferLockFlags(0);
    // SAFETY: unlocked below with the same flags.
    if unsafe { CVPixelBufferLockBaseAddress(buffer, flags) } != 0 {
        return None;
    }
    // SAFETY: the buffer is locked for the context's whole life: its base address holds the rows
    // it declares.
    let bitmap = unsafe {
        Bitmap::over_bgra(
            CVPixelBufferGetBaseAddress(buffer),
            CVPixelBufferGetWidth(buffer),
            CVPixelBufferGetHeight(buffer),
            CVPixelBufferGetBytesPerRow(buffer),
        )
    };
    let result = bitmap.map(|bitmap| draw(&bitmap));
    // SAFETY: locked above; the bitmap over it is gone.
    unsafe { CVPixelBufferUnlockBaseAddress(buffer, flags) };
    result
}

#[cfg(test)]
pub(crate) mod test_support {
    use std::ptr::NonNull;

    use objc2_core_foundation::CFRetained;
    use objc2_core_video::CVPixelBufferCreate;

    use super::*;

    pub(crate) fn white_buffer(width: usize, height: usize) -> Option<CFRetained<CVPixelBuffer>> {
        let mut buffer: *mut CVPixelBuffer = std::ptr::null_mut();
        // SAFETY: no attributes are passed, and `buffer` is a valid place for the result.
        let status = unsafe {
            CVPixelBufferCreate(None, width, height, kCVPixelFormatType_32BGRA, None, NonNull::from(&mut buffer))
        };
        if status != 0 {
            return None;
        }
        // SAFETY: a created buffer comes retained once, owned by us.
        let buffer = unsafe { CFRetained::from_raw(NonNull::new(buffer)?) };
        let flags = CVPixelBufferLockFlags(0);
        // SAFETY: unlocked below; while locked the base address holds `height` rows.
        unsafe {
            CVPixelBufferLockBaseAddress(&buffer, flags);
            std::ptr::write_bytes(
                CVPixelBufferGetBaseAddress(&buffer).cast::<u8>(),
                0xFF,
                CVPixelBufferGetBytesPerRow(&buffer) * height,
            );
            CVPixelBufferUnlockBaseAddress(&buffer, flags);
        }
        Some(buffer)
    }

    /// The green byte at `x`, `y`, rows from the top.
    pub(crate) fn green(buffer: &CVPixelBuffer, x: usize, y: usize) -> Option<u8> {
        with_bgra_bitmap(buffer, |bitmap| bitmap.pixel(x, y).map(|pixel| pixel[1])).flatten()
    }
}
