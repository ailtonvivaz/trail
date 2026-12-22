//! The hardware HEVC encoder a panel's video runs on, with the conversion of its BGRA surface into
//! the 4:2:0 buffers the encoder reads.

use std::ptr::{self, NonNull};
use std::sync::Arc;

use block2::RcBlock;
use objc2_core_foundation::{CFArray, CFBoolean, CFData, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMFormatDescription, CMSampleBuffer, CMTime, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
    kCMSampleAttachmentKey_NotSync, kCMTimeInvalid, kCMVideoCodecType_HEVC,
};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferCreateWithIOSurface, CVPixelBufferGetBaseAddressOfPlane,
    CVPixelBufferGetBytesPerRowOfPlane, CVPixelBufferGetHeightOfPlane, CVPixelBufferGetPixelFormatType,
    CVPixelBufferGetPlaneCount, CVPixelBufferGetWidthOfPlane, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferPool, CVPixelBufferUnlockBaseAddress, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferPoolMinimumBufferCountKey, kCVPixelBufferWidthKey,
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
};
use objc2_video_toolbox::{
    VTCompressionSession, VTEncodeInfoFlags, VTPixelTransferSession, VTSession, VTSessionSetProperty,
    kVTCompressionPropertyKey_AllowFrameReordering, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
    kVTCompressionPropertyKey_ProfileLevel, kVTCompressionPropertyKey_Quality, kVTCompressionPropertyKey_RealTime,
    kVTProfileLevel_HEVC_Main_AutoLevel, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::surface::Surface;

const NANOSECONDS: i32 = 1_000_000_000;
const KEYFRAME_INTERVAL_SECONDS: f64 = 2.0;

/// An encoded picture.
pub struct HevcSample {
    /// Length-prefixed NAL units.
    pub payload: Vec<u8>,
    /// The `hvcC` record of the sample's format.
    pub configuration: Option<Vec<u8>>,
    pub is_sync: bool,
}

/// A 4:2:0 pool buffer, never written again after the transfer that filled it.
#[derive(Clone)]
pub struct YuvBuffer(CFRetained<CVPixelBuffer>);

// SAFETY: retaining, releasing and locking a pixel buffer are thread safe, and nobody writes it
// after it was filled.
unsafe impl Send for YuvBuffer {}
// SAFETY: as above.
unsafe impl Sync for YuvBuffer {}

pub struct HevcEncoder {
    compression: CFRetained<VTCompressionSession>,
    transfer: CFRetained<VTPixelTransferSession>,
    pool: CFRetained<CVPixelBufferPool>,
}

// SAFETY: VideoToolbox sessions and Core Video pools may be used from any thread; the owner
// serializes the calls on them.
unsafe impl Send for HevcEncoder {}
// SAFETY: as above.
unsafe impl Sync for HevcEncoder {}

fn transport(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message.to_owned())
}

impl HevcEncoder {
    pub fn new(width: usize, height: usize, pool_buffers: usize) -> TrailResult<Self> {
        let unavailable = |status: i32| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The hardware HEVC encoder is unavailable for the video.",
            )
            .detail("osStatus", status.to_string())
        };
        let yes: &CFType = CFBoolean::new(true);
        // SAFETY: a constant string the framework exports.
        let specification = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder],
                &[yes],
            )
        };
        let mut compression: *mut VTCompressionSession = ptr::null_mut();
        // SAFETY: the dictionary holds what the header asks, there is no callback because every
        // frame carries its own handler, and the out pointer is a live local.
        let status = unsafe {
            VTCompressionSession::create(
                None,
                i32::try_from(width).unwrap_or(i32::MAX),
                i32::try_from(height).unwrap_or(i32::MAX),
                kCMVideoCodecType_HEVC,
                Some(specification.as_opaque()),
                None,
                None,
                None,
                ptr::null_mut(),
                NonNull::from(&mut compression),
            )
        };
        let compression = match NonNull::new(compression) {
            // SAFETY: a successful creation hands over one reference.
            Some(session) if status == 0 => unsafe { CFRetained::from_raw(session) },
            _ => return Err(unavailable(status)),
        };
        set_properties(&compression);
        // SAFETY: the session is alive.
        let prepared = unsafe { compression.prepare_to_encode_frames() };
        if prepared != 0 {
            LOG.debug("Video encoder could not prepare", &[("osStatus", LogValue::public(prepared))]);
        }

        let mut transfer: *mut VTPixelTransferSession = ptr::null_mut();
        // SAFETY: the out pointer is a live local.
        let status = unsafe { VTPixelTransferSession::create(None, NonNull::from(&mut transfer)) };
        let transfer = match NonNull::new(transfer) {
            // SAFETY: a successful creation hands over one reference.
            Some(session) if status == 0 => unsafe { CFRetained::from_raw(session) },
            _ => {
                // SAFETY: the session is not used after this.
                unsafe { compression.invalidate() };
                return Err(transport("The video pixel transfer could not be created."));
            }
        };
        let Some(pool) = pool(width, height, pool_buffers) else {
            // SAFETY: neither session is used after this.
            unsafe {
                compression.invalidate();
                transfer.invalidate();
            }
            return Err(transport("The video pixel pool could not be created."));
        };
        Ok(Self { compression, transfer, pool })
    }

    /// Converts the surface into a buffer of its own, so SimulatorKit can keep drawing.
    pub fn convert(&self, surface: &Surface) -> TrailResult<YuvBuffer> {
        let mut source: *mut CVPixelBuffer = ptr::null_mut();
        // SAFETY: the surface is live and the out pointer is a live local.
        let status = unsafe { CVPixelBufferCreateWithIOSurface(None, surface.raw(), None, NonNull::from(&mut source)) };
        let source = match NonNull::new(source) {
            // SAFETY: a successful creation hands over one reference.
            Some(buffer) if status == 0 => unsafe { CFRetained::from_raw(buffer) },
            _ => return Err(transport("The framebuffer could not be wrapped for the video.")),
        };
        let mut destination: *mut CVPixelBuffer = ptr::null_mut();
        // SAFETY: the pool is alive and the out pointer is a live local.
        let status =
            unsafe { CVPixelBufferPool::create_pixel_buffer(None, &self.pool, NonNull::from(&mut destination)) };
        let destination = match NonNull::new(destination) {
            // SAFETY: a successful creation hands over one reference.
            Some(buffer) if status == 0 => unsafe { CFRetained::from_raw(buffer) },
            _ => return Err(transport("The video pixel pool is exhausted.").retryable(true)),
        };
        // SAFETY: both buffers are alive.
        let status = unsafe { self.transfer.transfer_image(&source, &destination) };
        if status != 0 {
            return Err(transport("The framebuffer could not be converted for the video.")
                .detail("osStatus", status.to_string()));
        }
        Ok(YuvBuffer(destination))
    }

    /// Submits a picture presented `nanoseconds` after the video's start. `completion` runs once,
    /// on VideoToolbox's output thread, unless the returned status is not zero.
    pub fn encode(
        &self,
        picture: &YuvBuffer,
        nanoseconds: u64,
        completion: Arc<dyn Fn(Result<HevcSample, i32>) + Send + Sync>,
    ) -> i32 {
        let handler = RcBlock::new(move |status: i32, _: VTEncodeInfoFlags, sample: *mut CMSampleBuffer| {
            // SAFETY: the encoder lends the sample, or nil, for the duration of the call.
            let sample = unsafe { sample.as_ref() };
            let encoded = match sample {
                Some(sample) if status == 0 => read(sample).ok_or(status),
                _ => Err(status),
            };
            completion(encoded);
        });
        // SAFETY: a plain value constructor, and a constant the framework exports.
        let (time, invalid) =
            unsafe { (CMTime::new(i64::try_from(nanoseconds).unwrap_or(i64::MAX), NANOSECONDS), kCMTimeInvalid) };
        // SAFETY: the buffer is alive, and the session copies the block it keeps.
        unsafe {
            self.compression.encode_frame_with_output_handler(
                &picture.0,
                time,
                invalid,
                None,
                ptr::null_mut(),
                RcBlock::as_ptr(&handler),
            )
        }
    }

    /// Returns once every submitted picture was delivered, then releases the sessions.
    pub fn finish(&self) {
        // SAFETY: a constant the framework exports; the sessions are alive and unused afterwards.
        unsafe {
            let status = self.compression.complete_frames(kCMTimeInvalid);
            if status != 0 {
                LOG.debug("Video encoder did not drain", &[("osStatus", LogValue::public(status))]);
            }
            self.compression.invalidate();
            self.transfer.invalidate();
        }
    }
}

fn set_properties(compression: &VTCompressionSession) {
    let yes: &CFType = CFBoolean::new(true);
    let no: &CFType = CFBoolean::new(false);
    let interval = CFNumber::new_f64(KEYFRAME_INTERVAL_SECONDS);
    let quality = CFNumber::new_f64(0.75);
    // SAFETY: constant strings the framework exports.
    let properties: [(&CFString, &CFType); 5] = unsafe {
        [
            (kVTCompressionPropertyKey_RealTime, yes),
            (kVTCompressionPropertyKey_AllowFrameReordering, no),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, &interval),
            (kVTCompressionPropertyKey_Quality, &quality),
        ]
    };
    let session: &VTSession = compression;
    for (key, value) in properties {
        // SAFETY: each property is given the type its header declares.
        let status = unsafe { VTSessionSetProperty(session, key, Some(value)) };
        if status != 0 {
            LOG.debug(
                "Video encoder property refused",
                &[("key", LogValue::private(key.to_string())), ("osStatus", LogValue::public(status))],
            );
        }
    }
}

fn pool(width: usize, height: usize, buffers: usize) -> Option<CFRetained<CVPixelBufferPool>> {
    let number = |value: usize| CFNumber::new_i64(i64::try_from(value).unwrap_or(i64::MAX));
    let count = number(buffers);
    let count: &CFType = &count;
    // SAFETY: constant strings the framework exports.
    let (count_key, keys) = unsafe {
        (
            kCVPixelBufferPoolMinimumBufferCountKey,
            [
                kCVPixelBufferPixelFormatTypeKey,
                kCVPixelBufferWidthKey,
                kCVPixelBufferHeightKey,
                kCVPixelBufferIOSurfacePropertiesKey,
            ],
        )
    };
    let pool_attributes = CFDictionary::<CFString, CFType>::from_slices(&[count_key], &[count]);
    let format = CFNumber::new_i64(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange.into());
    let (width, height) = (number(width), number(height));
    let surface = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
    let values: [&CFType; 4] = [&format, &width, &height, surface.as_opaque()];
    let attributes = CFDictionary::<CFString, CFType>::from_slices(&keys, &values);
    let mut pool: *mut CVPixelBufferPool = ptr::null_mut();
    // SAFETY: the attributes hold what the keys ask and the out pointer is a live local.
    let status = unsafe {
        CVPixelBufferPool::create(
            None,
            Some(pool_attributes.as_opaque()),
            Some(attributes.as_opaque()),
            NonNull::from(&mut pool),
        )
    };
    // SAFETY: a successful creation hands over one reference.
    NonNull::new(pool).filter(|_| status == 0).map(|pool| unsafe { CFRetained::from_raw(pool) })
}

fn read(sample: &CMSampleBuffer) -> Option<HevcSample> {
    // SAFETY: the sample buffer is alive.
    let data = unsafe { sample.data_is_ready().then(|| sample.data_buffer()).flatten() }?;
    // SAFETY: the block buffer is alive.
    let length = unsafe { data.data_length() };
    let mut payload = vec![0; length];
    let destination = NonNull::new(payload.as_mut_ptr())?.cast();
    // SAFETY: the destination holds exactly the number of bytes asked for.
    if length == 0 || unsafe { data.copy_data_bytes(0, length, destination) } != 0 {
        return None;
    }
    // SAFETY: the sample buffer is alive.
    let configuration = unsafe { sample.format_description() }.and_then(|format| hvcc(&format));
    // SAFETY: the sample buffer is alive and nothing is created.
    let is_sync = match unsafe { sample.sample_attachments_array(false) } {
        Some(attachments) => {
            // SAFETY: CoreMedia documents this array as one dictionary with string keys per sample.
            let attachments: &CFArray<CFDictionary<CFString, CFType>> = unsafe { attachments.cast_unchecked() };
            // SAFETY: a constant string the framework exports.
            let key = unsafe { kCMSampleAttachmentKey_NotSync };
            !attachments.get(0).is_some_and(|first| first.contains_key(key))
        }
        None => true,
    };
    Some(HevcSample { payload, configuration, is_sync })
}

fn hvcc(format: &CMFormatDescription) -> Option<Vec<u8>> {
    // SAFETY: a constant string the framework exports.
    let key = unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms };
    // SAFETY: the description is alive.
    let atoms = unsafe { format.extension(key) }?;
    let atoms = atoms.downcast_ref::<CFDictionary>()?;
    // SAFETY: the keys of a property list dictionary are strings and its values are objects.
    let atoms: &CFDictionary<CFString, CFType> = unsafe { atoms.cast_unchecked() };
    let atom = atoms.get(&CFString::from_static_str("hvcC"))?;
    atom.downcast_ref::<CFData>().map(CFData::to_vec)
}

struct Unlock<'a>(&'a CVPixelBuffer);

impl Drop for Unlock<'_> {
    fn drop(&mut self) {
        // SAFETY: locked with the same flags by the value that made this guard.
        unsafe { CVPixelBufferUnlockBaseAddress(self.0, CVPixelBufferLockFlags::ReadOnly) };
    }
}

impl YuvBuffer {
    /// Whether two pool buffers hold the same picture, byte for byte. The simulator's pixels
    /// reach the pool through a deterministic conversion, so a still screen compares equal.
    pub fn identical_pixels(&self, other: &Self) -> bool {
        let (left, right) = (&*self.0, &*other.0);
        if CVPixelBufferGetPixelFormatType(left) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || CVPixelBufferGetPixelFormatType(right) != CVPixelBufferGetPixelFormatType(left)
            || CVPixelBufferGetPlaneCount(left) != 2
            || CVPixelBufferGetPlaneCount(right) != 2
        {
            return false;
        }
        // SAFETY: the buffer is alive; the guard unlocks it.
        if unsafe { CVPixelBufferLockBaseAddress(left, CVPixelBufferLockFlags::ReadOnly) } != 0 {
            return false;
        }
        let _left = Unlock(left);
        // SAFETY: as above.
        if unsafe { CVPixelBufferLockBaseAddress(right, CVPixelBufferLockFlags::ReadOnly) } != 0 {
            return false;
        }
        let _right = Unlock(right);
        (0..2).all(|plane| {
            let width = CVPixelBufferGetWidthOfPlane(left, plane);
            let height = CVPixelBufferGetHeightOfPlane(left, plane);
            let bytes = width * if plane == 0 { 1 } else { 2 };
            let left_stride = CVPixelBufferGetBytesPerRowOfPlane(left, plane);
            let right_stride = CVPixelBufferGetBytesPerRowOfPlane(right, plane);
            let left_base = CVPixelBufferGetBaseAddressOfPlane(left, plane);
            let right_base = CVPixelBufferGetBaseAddressOfPlane(right, plane);
            if width == 0
                || height == 0
                || CVPixelBufferGetWidthOfPlane(right, plane) != width
                || CVPixelBufferGetHeightOfPlane(right, plane) != height
                || left_stride < bytes
                || right_stride < bytes
                || left_base.is_null()
                || right_base.is_null()
            {
                return false;
            }
            (0..height).all(|row| {
                // SAFETY: both planes are locked and hold `height` rows of at least `bytes` bytes.
                unsafe {
                    std::slice::from_raw_parts(left_base.cast::<u8>().add(row * left_stride), bytes)
                        == std::slice::from_raw_parts(right_base.cast::<u8>().add(row * right_stride), bytes)
                }
            })
        })
    }
}
