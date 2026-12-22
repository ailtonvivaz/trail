//! A decoded picture, compared under its base address lock.

use objc2_core_foundation::CFRetained;
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_32BGRA,
};

use crate::video_picture_comparison::{BgraPicture, VideoPictureComparison};

pub(crate) struct Picture(pub(super) CFRetained<CVPixelBuffer>);

impl Picture {
    pub fn same(&self, other: &Picture) -> bool {
        same_pictures(&self.0, &other.0)
    }
}

struct Locked<'a>(&'a CVPixelBuffer);

impl<'a> Locked<'a> {
    fn new(buffer: &'a CVPixelBuffer) -> Option<Self> {
        // SAFETY: a live pixel buffer; the matching unlock is in `drop`.
        let status = unsafe { CVPixelBufferLockBaseAddress(buffer, CVPixelBufferLockFlags::ReadOnly) };
        (status == 0).then_some(Self(buffer))
    }

    fn picture(&self) -> Option<BgraPicture<'_>> {
        let (width, height) = (CVPixelBufferGetWidth(self.0), CVPixelBufferGetHeight(self.0));
        let bytes_per_row = CVPixelBufferGetBytesPerRow(self.0);
        let base = CVPixelBufferGetBaseAddress(self.0).cast::<u8>();
        if base.is_null() || width == 0 || height == 0 || bytes_per_row < width * 4 {
            return None;
        }
        let length = bytes_per_row * (height - 1) + width * 4;
        // SAFETY: while locked, the buffer holds `height` rows `bytes_per_row` apart, the last at
        // least as long as its pixels; the slice does not outlive the lock.
        let bytes = unsafe { std::slice::from_raw_parts(base, length) };
        Some(BgraPicture { bytes, bytes_per_row, width, height })
    }
}

impl Drop for Locked<'_> {
    fn drop(&mut self) {
        // SAFETY: locked in `new` with the same flags. The status says nothing that can be acted on.
        unsafe { CVPixelBufferUnlockBaseAddress(self.0, CVPixelBufferLockFlags::ReadOnly) };
    }
}

/// Whether two 32-bit BGRA pixel buffers show the same screen (`VideoPictureComparison`); pictures
/// that cannot be read differ.
pub fn same_pictures(lhs: &CVPixelBuffer, rhs: &CVPixelBuffer) -> bool {
    let bgra = |buffer: &CVPixelBuffer| CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA;
    if !bgra(lhs) || !bgra(rhs) {
        return false;
    }
    let (Some(lhs), Some(rhs)) = (Locked::new(lhs), Locked::new(rhs)) else { return false };
    match (lhs.picture(), rhs.picture()) {
        (Some(lhs), Some(rhs)) => VideoPictureComparison::same(lhs, rhs),
        _ => false,
    }
}
