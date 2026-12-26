use std::ffi::c_void;
use std::ptr::NonNull;

use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_io_surface::{
    IOSurfaceLockOptions, IOSurfaceRef, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfaceHeight,
    kIOSurfacePixelFormat, kIOSurfaceWidth,
};

/// `'BGRA'`.
pub const BGRA: u32 = 0x4247_5241;

/// A retained IOSurface. Its pixels belong to whoever draws into it, so they are only read and
/// written under the surface's lock.
#[derive(Debug, Clone)]
pub struct Surface(CFRetained<IOSurfaceRef>);

// SAFETY: an IOSurface is made to be shared between threads and processes; retain and release are
// atomic and the getters read immutable properties or go through the kernel.
unsafe impl Send for Surface {}
// SAFETY: as above.
unsafe impl Sync for Surface {}

impl Surface {
    pub(crate) fn from_retained(surface: CFRetained<IOSurfaceRef>) -> Self {
        Self(surface)
    }

    /// A new BGRA surface of its own, with rows of `width * 4` bytes or more.
    pub fn new_bgra(width: usize, height: usize) -> Option<Self> {
        Self::with_stride(width, height, width.checked_mul(4)?)
    }

    pub(crate) fn with_stride(width: usize, height: usize, bytes_per_row: usize) -> Option<Self> {
        if width == 0 || height == 0 {
            return None;
        }
        let number = |value: usize| CFNumber::new_i64(i64::try_from(value).unwrap_or(i64::MAX));
        // SAFETY: the keys are constants the framework exports.
        let keys: [&CFString; 5] = unsafe {
            [kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat]
        };
        let values =
            [number(width), number(height), number(4), number(bytes_per_row), CFNumber::new_i64(i64::from(BGRA))];
        let references: Vec<&CFNumber> = values.iter().map(|value| &**value).collect();
        let properties = CFDictionary::from_slices(&keys, &references);
        // SAFETY: every key has the number type IOSurface documents for it.
        unsafe { IOSurfaceRef::new(properties.as_opaque()) }.map(Self)
    }

    pub fn width(&self) -> usize {
        self.0.width()
    }

    pub fn height(&self) -> usize {
        self.0.height()
    }

    pub fn bytes_per_row(&self) -> usize {
        self.0.bytes_per_row()
    }

    pub fn bytes_per_element(&self) -> usize {
        self.0.bytes_per_element()
    }

    pub fn pixel_format(&self) -> u32 {
        self.0.pixel_format()
    }

    pub fn seed(&self) -> u32 {
        self.0.seed()
    }

    /// The surface for the Apple calls of this module's siblings.
    pub(crate) fn raw(&self) -> &IOSurfaceRef {
        &self.0
    }

    /// Runs `body` over the rows, `bytes_per_row` apart, under a read lock. `None` when the lock
    /// is refused.
    pub fn read<R>(&self, body: impl FnOnce(&[u8], usize) -> R) -> Option<R> {
        self.locked(IOSurfaceLockOptions::ReadOnly, |base, length, stride| {
            // SAFETY: the lock keeps the mapping of `length` bytes until it is released below.
            body(unsafe { std::slice::from_raw_parts(base.as_ptr().cast(), length) }, stride)
        })
    }

    /// Runs `body` over the rows under a write lock. `None` when the lock is refused.
    pub fn write<R>(&self, body: impl FnOnce(&mut [u8], usize) -> R) -> Option<R> {
        self.locked(IOSurfaceLockOptions(0), |base, length, stride| {
            // SAFETY: the lock keeps the mapping of `length` bytes until it is released below, and
            // this process hands out no other reference to it while `body` runs.
            body(unsafe { std::slice::from_raw_parts_mut(base.as_ptr().cast(), length) }, stride)
        })
    }

    fn locked<R>(
        &self,
        options: IOSurfaceLockOptions,
        body: impl FnOnce(NonNull<c_void>, usize, usize) -> R,
    ) -> Option<R> {
        // SAFETY: a null seed pointer is allowed.
        if unsafe { self.0.lock(options, std::ptr::null_mut()) } != 0 {
            return None;
        }
        let stride = self.bytes_per_row();
        let result = stride.checked_mul(self.height()).map(|length| body(self.0.base_address(), length, stride));
        // SAFETY: as for the lock above, with the same options.
        let status = unsafe { self.0.unlock(options, std::ptr::null_mut()) };
        debug_assert_eq!(status, 0);
        result
    }

    /// Whether `value` is an IOSurface.
    pub(crate) fn is_surface(value: &CFType) -> bool {
        value.downcast_ref::<IOSurfaceRef>().is_some()
    }
}
