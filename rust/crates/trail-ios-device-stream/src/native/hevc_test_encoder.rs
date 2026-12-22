//! Real parameter sets from the Mac's HEVC encoder.

use std::ffi::c_int;
use std::ptr::{self, NonNull};
use std::sync::{Arc, Mutex, PoisonError};

use block2::RcBlock;
use objc2_core_foundation::CFRetained;
use objc2_core_media::{
    CMSampleBuffer, CMTime, CMVideoFormatDescriptionGetHEVCParameterSetAtIndex, kCMTimeInvalid, kCMVideoCodecType_HEVC,
};
use objc2_core_video::{CVPixelBuffer, CVPixelBufferCreate, kCVPixelFormatType_32BGRA};
use objc2_video_toolbox::{VTCompressionSession, VTEncodeInfoFlags};

pub(crate) struct ParameterSets {
    pub vps: Vec<u8>,
    pub sps: Vec<u8>,
    pub pps: Vec<u8>,
}

fn parameter_sets(sample: &CMSampleBuffer) -> Option<ParameterSets> {
    // SAFETY: the sample buffer is alive.
    let format = unsafe { sample.format_description() }?;
    let set = |index: usize| {
        let mut pointer: *const u8 = ptr::null();
        let mut size = 0;
        // SAFETY: the description is alive and the out pointers are live locals or null.
        let status = unsafe {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                &format,
                index,
                &mut pointer,
                &mut size,
                ptr::null_mut(),
                ptr::null_mut::<c_int>(),
            )
        };
        // SAFETY: on success the pointer is to `size` bytes the description owns, copied while it
        // is alive.
        (status == 0 && !pointer.is_null()).then(|| unsafe { std::slice::from_raw_parts(pointer, size) }.to_vec())
    };
    Some(ParameterSets { vps: set(0)?, sps: set(1)?, pps: set(2)? })
}

/// One flat frame of `width` x `height`, encoded; `None` when this Mac has no HEVC encoder.
pub(crate) fn encoded_parameter_sets(width: i32, height: i32) -> Option<ParameterSets> {
    let mut session: *mut VTCompressionSession = ptr::null_mut();
    // SAFETY: there is no callback because the frame carries its own handler; the out pointer is a
    // live local.
    let status = unsafe {
        VTCompressionSession::create(
            None,
            width,
            height,
            kCMVideoCodecType_HEVC,
            None,
            None,
            None,
            None,
            ptr::null_mut(),
            NonNull::from(&mut session),
        )
    };
    // SAFETY: a successful creation hands over one reference.
    let session = NonNull::new(session).filter(|_| status == 0).map(|s| unsafe { CFRetained::from_raw(s) })?;
    let mut picture: *mut CVPixelBuffer = ptr::null_mut();
    // SAFETY: the out pointer is a live local.
    let status = unsafe {
        CVPixelBufferCreate(
            None,
            usize::try_from(width).ok()?,
            usize::try_from(height).ok()?,
            kCVPixelFormatType_32BGRA,
            None,
            NonNull::from(&mut picture),
        )
    };
    // SAFETY: a successful creation hands over one reference.
    let picture = NonNull::new(picture).filter(|_| status == 0).map(|p| unsafe { CFRetained::from_raw(p) })?;

    let captured: Arc<Mutex<Option<ParameterSets>>> = Arc::default();
    let sink = captured.clone();
    let handler = RcBlock::new(move |_: i32, _: VTEncodeInfoFlags, sample: *mut CMSampleBuffer| {
        // SAFETY: the encoder lends the sample, or nil, for the duration of the call.
        if let Some(sets) = unsafe { sample.as_ref() }.and_then(parameter_sets) {
            *sink.lock().unwrap_or_else(PoisonError::into_inner) = Some(sets);
        }
    });
    // SAFETY: a plain value constructor, and a constant the framework exports.
    let (zero, invalid) = unsafe { (CMTime::new(0, 1), kCMTimeInvalid) };
    // SAFETY: the picture is alive, and the session copies the block it keeps.
    let status = unsafe {
        session.encode_frame_with_output_handler(
            &picture,
            zero,
            invalid,
            None,
            ptr::null_mut(),
            RcBlock::as_ptr(&handler),
        )
    };
    // SAFETY: the session is alive, and unused after it is invalidated.
    unsafe {
        session.complete_frames(invalid);
        session.invalidate();
    }
    (status == 0).then(|| captured.lock().unwrap_or_else(PoisonError::into_inner).take()).flatten()
}
