//! 32BGRA pixel buffers: pools, copies, crops, turns and fits.

use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::ptr::{self, NonNull};

use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_video::{
    CVImageBufferGetCleanRect, CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow,
    CVPixelBufferGetHeight, CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferPool, CVPixelBufferUnlockBaseAddress, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA,
};
use objc2_video_toolbox::{
    VTPixelRotationSession, VTPixelTransferSession, VTSession, VTSessionSetProperty,
    kVTPixelRotationPropertyKey_Rotation, kVTPixelTransferPropertyKey_ScalingMode, kVTRotation_180, kVTRotation_CCW90,
    kVTRotation_CW90, kVTScalingMode_Letterbox,
};

/// The part of a picture that shows the screen, in pixels from the top left.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct VisibleRect {
    pub x: usize,
    pub y: usize,
    pub width: usize,
    pub height: usize,
}

pub(crate) fn size(buffer: &CVPixelBuffer) -> (usize, usize) {
    (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
}

/// What shows of `buffer`: its clean aperture when smaller than it, else `visible` anchored top
/// left when smaller (encoder block padding sits on the right and bottom), else all of it.
pub(crate) fn visible_rect(buffer: &CVPixelBuffer, visible: Option<(usize, usize)>) -> VisibleRect {
    let (width, height) = size(buffer);
    let clean = CVImageBufferGetCleanRect(buffer);
    let rounded = |value: f64| value.round().max(0.0) as usize;
    if clean.size.width > 0.0
        && clean.size.height > 0.0
        && (rounded(clean.size.width) < width || rounded(clean.size.height) < height)
    {
        // CoreVideo measures the origin of the clean rect from the bottom left.
        let x = rounded(clean.origin.x);
        let y = rounded(height as f64 - clean.origin.y - clean.size.height);
        return VisibleRect {
            x,
            y,
            width: width.saturating_sub(x).min(rounded(clean.size.width)),
            height: height.saturating_sub(y).min(rounded(clean.size.height)),
        };
    }
    if let Some((w, h)) = visible
        && w > 0
        && h > 0
        && w <= width
        && h <= height
        && (w < width || h < height)
    {
        return VisibleRect { x: 0, y: 0, width: w, height: h };
    }
    VisibleRect { x: 0, y: 0, width, height }
}

/// The attributes of IOSurface-backed 32BGRA buffers, of `size` when given.
pub(crate) fn attributes(size: Option<(usize, usize)>) -> CFRetained<CFDictionary<CFString, CFType>> {
    // SAFETY: constant strings the framework exports for the life of the process.
    let (format_key, width_key, height_key, surface_key): (&CFString, &CFString, &CFString, &CFString) = unsafe {
        (
            kCVPixelBufferPixelFormatTypeKey,
            kCVPixelBufferWidthKey,
            kCVPixelBufferHeightKey,
            kCVPixelBufferIOSurfacePropertiesKey,
        )
    };
    let format = CFNumber::new_i64(kCVPixelFormatType_32BGRA.into());
    let surface = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
    let mut keys: Vec<&CFString> = vec![format_key, surface_key];
    let mut values: Vec<&CFType> = vec![&format, surface.as_opaque()];
    let numbers = size.map(|(width, height)| (CFNumber::new_i64(width as i64), CFNumber::new_i64(height as i64)));
    if let Some((width, height)) = &numbers {
        keys.extend([width_key, height_key]);
        values.extend([&**width as &CFType, &**height as &CFType]);
    }
    CFDictionary::from_slices(&keys, &values)
}

pub(crate) struct Pool(CFRetained<CVPixelBufferPool>);

impl Pool {
    pub(crate) fn new(width: usize, height: usize) -> Result<Self, String> {
        let attributes = attributes(Some((width, height)));
        let mut pool: *mut CVPixelBufferPool = ptr::null_mut();
        // SAFETY: the attributes hold what their keys ask, and the out pointer is a live local.
        let status =
            unsafe { CVPixelBufferPool::create(None, None, Some(attributes.as_opaque()), NonNull::from(&mut pool)) };
        match NonNull::new(pool) {
            // SAFETY: a successful creation hands over one reference.
            Some(pool) if status == 0 => Ok(Self(unsafe { CFRetained::from_raw(pool) })),
            _ => Err(format!("pixel pool {status}")),
        }
    }

    pub(crate) fn buffer(&self) -> Result<CFRetained<CVPixelBuffer>, String> {
        buffer_from(&self.0)
    }
}

pub(crate) fn buffer_from(pool: &CVPixelBufferPool) -> Result<CFRetained<CVPixelBuffer>, String> {
    let mut buffer: *mut CVPixelBuffer = ptr::null_mut();
    // SAFETY: the pool is alive and the out pointer is a live local.
    let status = unsafe { CVPixelBufferPool::create_pixel_buffer(None, pool, NonNull::from(&mut buffer)) };
    match NonNull::new(buffer) {
        // SAFETY: a successful creation hands over one reference.
        Some(buffer) if status == 0 => Ok(unsafe { CFRetained::from_raw(buffer) }),
        _ => Err(format!("pixel buffer {status}")),
    }
}

/// A buffer's bytes locked for as long as this lives.
struct Locked<'a> {
    buffer: &'a CVPixelBuffer,
    flags: CVPixelBufferLockFlags,
    base: *mut u8,
    stride: usize,
}

impl<'a> Locked<'a> {
    fn new(buffer: &'a CVPixelBuffer, flags: CVPixelBufferLockFlags) -> Result<Self, String> {
        // SAFETY: the buffer is alive; `drop` unlocks with the same flags.
        let status = unsafe { CVPixelBufferLockBaseAddress(buffer, flags) };
        if status != 0 {
            return Err(format!("pixel buffer lock {status}"));
        }
        let locked = Self {
            buffer,
            flags,
            base: CVPixelBufferGetBaseAddress(buffer).cast(),
            stride: CVPixelBufferGetBytesPerRow(buffer),
        };
        if locked.base.is_null() { Err("pixel buffer without bytes".to_owned()) } else { Ok(locked) }
    }
}

impl Drop for Locked<'_> {
    fn drop(&mut self) {
        // SAFETY: paired with the successful lock in `new`.
        unsafe { CVPixelBufferUnlockBaseAddress(self.buffer, self.flags) };
    }
}

/// Copies `rect` of `source` to the top left of `destination`, as far as both reach.
pub(crate) fn copy_rect(source: &CVPixelBuffer, rect: VisibleRect, destination: &CVPixelBuffer) -> Result<(), String> {
    let from = Locked::new(source, CVPixelBufferLockFlags::ReadOnly)?;
    let to = Locked::new(destination, CVPixelBufferLockFlags::empty())?;
    let (source_width, source_height) = size(source);
    let (width, height) = size(destination);
    let columns = rect.width.min(width).min(source_width.saturating_sub(rect.x));
    let rows = rect.height.min(height).min(source_height.saturating_sub(rect.y));
    for row in 0..rows {
        // SAFETY: both buffers are locked, packed four bytes a pixel, and the row and columns are
        // within each one's width and height.
        unsafe {
            ptr::copy_nonoverlapping(
                from.base.add((rect.y + row) * from.stride + rect.x * 4),
                to.base.add(row * to.stride),
                columns * 4,
            );
        }
    }
    Ok(())
}

/// Turns a decoded frame upright and fits it, letterboxed, into the canvas.
pub(crate) struct Upright {
    transfer: CFRetained<VTPixelTransferSession>,
    rotations: HashMap<i64, CFRetained<VTPixelRotationSession>>,
    rotated: HashMap<(usize, usize), Pool>,
    cropped: HashMap<(usize, usize), Pool>,
}

impl Upright {
    pub(crate) fn new() -> Result<Self, String> {
        let mut session: *mut VTPixelTransferSession = ptr::null_mut();
        // SAFETY: the out pointer is a live local.
        let status = unsafe { VTPixelTransferSession::create(None, NonNull::from(&mut session)) };
        let Some(session) = NonNull::new(session).filter(|_| status == 0) else {
            return Err(format!("pixel transfer {status}"));
        };
        // SAFETY: a successful creation hands over one reference.
        let transfer = unsafe { CFRetained::from_raw(session) };
        // SAFETY: a transfer session is a `VTSession`, and the key takes this string.
        unsafe {
            let session: &VTSession = &*(std::ptr::from_ref::<VTPixelTransferSession>(&transfer).cast());
            VTSessionSetProperty(session, kVTPixelTransferPropertyKey_ScalingMode, Some(kVTScalingMode_Letterbox));
        }
        Ok(Self { transfer, rotations: HashMap::new(), rotated: HashMap::new(), cropped: HashMap::new() })
    }

    /// `source` less its padding, turned `quarter_turns` clockwise, in a buffer of `pool`.
    pub(crate) fn upright(
        &mut self,
        source: &CVPixelBuffer,
        visible: (usize, usize),
        quarter_turns: i64,
        pool: &CVPixelBufferPool,
    ) -> Result<CFRetained<CVPixelBuffer>, String> {
        let rect = visible_rect(source, Some(visible));
        let (width, height) = size(source);
        let whole = rect.x == 0 && rect.y == 0 && rect.width == width && rect.height == height;
        let cropped = if whole || rect.width == 0 || rect.height == 0 {
            None
        } else {
            let pool = pool_of(&mut self.cropped, (rect.width, rect.height))?;
            let destination = pool.buffer()?;
            copy_rect(source, rect, &destination)?;
            Some(destination)
        };
        let cropped: &CVPixelBuffer = cropped.as_deref().unwrap_or(source);
        let turned = if quarter_turns == 0 { None } else { Some(self.rotate(cropped, quarter_turns)?) };
        let turned: &CVPixelBuffer = turned.as_deref().unwrap_or(cropped);
        let destination = buffer_from(pool)?;
        // SAFETY: the session and both buffers are alive.
        let status = unsafe { self.transfer.transfer_image(turned, &destination) };
        if status != 0 {
            return Err(format!("frame not fitted {status}"));
        }
        Ok(destination)
    }

    fn rotate(&mut self, source: &CVPixelBuffer, quarter_turns: i64) -> Result<CFRetained<CVPixelBuffer>, String> {
        let (width, height) = size(source);
        let turned = if quarter_turns % 2 == 1 { (height, width) } else { (width, height) };
        if let Entry::Vacant(rotation_session) = self.rotations.entry(quarter_turns) {
            let mut session: *mut VTPixelRotationSession = ptr::null_mut();
            // SAFETY: the out pointer is a live local.
            let status = unsafe { VTPixelRotationSession::create(None, NonNull::from(&mut session)) };
            let Some(session) = NonNull::new(session).filter(|_| status == 0) else {
                return Err(format!("pixel rotation {status}"));
            };
            // SAFETY: a successful creation hands over one reference.
            let session = unsafe { CFRetained::from_raw(session) };
            // SAFETY: a rotation session is a `VTSession`, and the key takes these strings.
            unsafe {
                let rotation = match quarter_turns {
                    1 => kVTRotation_CW90,
                    2 => kVTRotation_180,
                    _ => kVTRotation_CCW90,
                };
                let base: &VTSession = &*(std::ptr::from_ref::<VTPixelRotationSession>(&session).cast());
                VTSessionSetProperty(base, kVTPixelRotationPropertyKey_Rotation, Some(rotation));
            }
            rotation_session.insert(session);
        }
        let destination = pool_of(&mut self.rotated, turned)?.buffer()?;
        let session = self.rotations.get(&quarter_turns).ok_or("pixel rotation missing")?;
        // SAFETY: the session and both buffers are alive.
        let status = unsafe { session.rotate_image(source, &destination) };
        if status != 0 {
            return Err(format!("frame not turned {status}"));
        }
        Ok(destination)
    }
}

fn pool_of(pools: &mut HashMap<(usize, usize), Pool>, size: (usize, usize)) -> Result<&Pool, String> {
    Ok(match pools.entry(size) {
        Entry::Occupied(entry) => entry.into_mut(),
        Entry::Vacant(entry) => entry.insert(Pool::new(size.0, size.1)?),
    })
}

impl Drop for Upright {
    fn drop(&mut self) {
        // SAFETY: the sessions are alive and nothing uses them after this.
        unsafe {
            self.transfer.invalidate();
            for session in self.rotations.values() {
                session.invalidate();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use objc2_core_video::{
        CVAttachmentMode, CVPixelBufferCreate, kCVImageBufferCleanApertureHeightKey,
        kCVImageBufferCleanApertureHorizontalOffsetKey, kCVImageBufferCleanApertureKey,
        kCVImageBufferCleanApertureVerticalOffsetKey, kCVImageBufferCleanApertureWidthKey, kCVReturnSuccess,
    };

    use super::*;

    /// A 1184x2576 picture whose 1179x2556 aperture sits at these offsets from its center.
    fn padded(horizontal: f64, vertical: f64) -> CFRetained<CVPixelBuffer> {
        let mut buffer: *mut CVPixelBuffer = ptr::null_mut();
        // SAFETY: the out pointer is a live local and the format is a constant CoreVideo knows.
        let status = unsafe {
            CVPixelBufferCreate(None, 1184, 2576, kCVPixelFormatType_32BGRA, None, NonNull::from(&mut buffer))
        };
        assert_eq!(status, kCVReturnSuccess);
        // SAFETY: a successful creation hands over one reference.
        let buffer = unsafe { CFRetained::from_raw(NonNull::new(buffer).unwrap()) };
        let numbers = [1179.0, 2556.0, horizontal, vertical].map(CFNumber::new_f64);
        // SAFETY: constant strings the framework exports, and an aperture made of the numbers it asks for.
        unsafe {
            let aperture = CFDictionary::<CFString, CFNumber>::from_slices(
                &[
                    kCVImageBufferCleanApertureWidthKey,
                    kCVImageBufferCleanApertureHeightKey,
                    kCVImageBufferCleanApertureHorizontalOffsetKey,
                    kCVImageBufferCleanApertureVerticalOffsetKey,
                ],
                &numbers.each_ref().map(|number| &**number),
            );
            buffer.set_attachment(
                kCVImageBufferCleanApertureKey,
                aperture.as_opaque(),
                CVAttachmentMode::ShouldPropagate,
            );
        }
        buffer
    }

    #[test]
    fn padding_below_and_to_the_right_leaves_the_visible_part_at_the_top_left() {
        let rect = visible_rect(&padded(-2.5, -10.0), None);
        assert_eq!(rect, VisibleRect { x: 0, y: 0, width: 1179, height: 2556 });
    }

    #[test]
    fn padding_above_moves_the_visible_part_down() {
        let rect = visible_rect(&padded(-2.5, 10.0), None);
        assert_eq!(rect, VisibleRect { x: 0, y: 20, width: 1179, height: 2556 });
    }
}
