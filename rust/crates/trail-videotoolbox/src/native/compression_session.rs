use std::collections::HashMap;
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};

use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_media::{CMSampleBuffer, CMTime, kCMTimeInvalid, kCMVideoCodecType_H264};
use objc2_video_toolbox::{
    VTCompressionSession, VTEncodeInfoFlags, VTSession, VTSessionSetProperty,
    kVTCompressionPropertyKey_AllowFrameReordering, kVTCompressionPropertyKey_AllowOpenGOP,
    kVTCompressionPropertyKey_AverageBitRate, kVTCompressionPropertyKey_ExpectedFrameRate,
    kVTCompressionPropertyKey_MaxKeyFrameInterval, kVTCompressionPropertyKey_MaximizePowerEfficiency,
    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kVTCompressionPropertyKey_ProfileLevel,
    kVTCompressionPropertyKey_RealTime, kVTEncodeFrameOptionKey_ForceKeyFrame, kVTProfileLevel_H264_High_AutoLevel,
    kVTProfileLevel_H264_Main_AutoLevel, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder,
    kVTVideoEncoderSpecification_EnableLowLatencyRateControl,
};
use trail_logging::{Area, Logger};

use super::{PixelBuffer, Sample};
use crate::session_selector::H264RateControlMode;

static LOG: Logger = Logger::new(Area::Media, "h264-encoding");

/// What the encoder said about one frame.
pub(crate) struct FrameReport<'a> {
    pub token: usize,
    pub status: i32,
    pub dropped: bool,
    pub sample: Option<Sample<'a>>,
}

pub(crate) type FrameHandler = Box<dyn Fn(FrameReport<'_>) + Send + Sync>;

/// The handlers of the live sessions. The encoder is given a number rather than an address, so a
/// callback that outlives its session finds nothing instead of freed memory.
static HANDLERS: LazyLock<Mutex<HashMap<usize, Arc<FrameHandler>>>> = LazyLock::new(Mutex::default);

fn handlers() -> MutexGuard<'static, HashMap<usize, Arc<FrameHandler>>> {
    HANDLERS.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A handler's registration, removed with it.
struct Route(usize);

impl Route {
    fn new(handler: FrameHandler) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(1);
        let route = NEXT.fetch_add(1, Ordering::Relaxed);
        handlers().insert(route, Arc::new(handler));
        Self(route)
    }
}

impl Drop for Route {
    fn drop(&mut self) {
        handlers().remove(&self.0);
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Property {
    RealTime,
    AllowFrameReordering,
    AllowOpenGop,
    PrioritizeEncodingSpeedOverQuality,
    MaximizePowerEfficiency,
    ProfileLevel,
    ExpectedFrameRate,
    AverageBitRate,
    MaxKeyFrameInterval,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum PropertyValue {
    Bool(bool),
    Number(i64),
    Profile(H264RateControlMode),
}

pub(crate) fn profile_level(mode: H264RateControlMode) -> &'static CFString {
    // SAFETY: constant strings the framework exports for the life of the process.
    unsafe {
        match mode {
            H264RateControlMode::LowLatency => kVTProfileLevel_H264_High_AutoLevel,
            H264RateControlMode::Compatible => kVTProfileLevel_H264_Main_AutoLevel,
        }
    }
}

fn encoder_specification(low_latency: bool) -> CFRetained<CFDictionary<CFString, CFType>> {
    // SAFETY: constant strings the framework exports for the life of the process.
    let (hardware, latency) = unsafe {
        (
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl,
        )
    };
    let yes: &CFType = CFBoolean::new(true);
    if low_latency {
        CFDictionary::from_slices(&[hardware, latency], &[yes, yes])
    } else {
        CFDictionary::from_slices(&[hardware], &[yes])
    }
}

pub(crate) struct CompressionSession {
    session: CFRetained<VTCompressionSession>,
    invalidated: bool,
    _route: Route,
}

// SAFETY: a compression session is a Core Foundation object VideoToolbox lets any thread use; its
// owner here additionally serializes every call behind a lock.
unsafe impl Send for CompressionSession {}

impl CompressionSession {
    pub(crate) fn create(width: i32, height: i32, low_latency: bool, handler: FrameHandler) -> Result<Self, i32> {
        let route = Route::new(handler);
        let specification = encoder_specification(low_latency);
        let mut session: *mut VTCompressionSession = ptr::null_mut();
        // SAFETY: the dictionary holds strings and booleans as the header asks, the callback has the
        // declared signature, its context is a plain number, and the out pointer is a live local.
        let status = unsafe {
            VTCompressionSession::create(
                None,
                width,
                height,
                kCMVideoCodecType_H264,
                Some(specification.as_opaque()),
                None,
                None,
                Some(output_callback),
                route.0 as *mut c_void,
                NonNull::from(&mut session),
            )
        };
        match NonNull::new(session) {
            // SAFETY: a successful creation hands over one reference to the new session.
            Some(session) if status == 0 => {
                Ok(Self { session: unsafe { CFRetained::from_raw(session) }, invalidated: false, _route: route })
            }
            _ => Err(status),
        }
    }

    pub(crate) fn set(&self, property: Property, value: PropertyValue) -> i32 {
        // SAFETY: constant strings the framework exports for the life of the process.
        let key = unsafe {
            match property {
                Property::RealTime => kVTCompressionPropertyKey_RealTime,
                Property::AllowFrameReordering => kVTCompressionPropertyKey_AllowFrameReordering,
                Property::AllowOpenGop => kVTCompressionPropertyKey_AllowOpenGOP,
                Property::PrioritizeEncodingSpeedOverQuality => {
                    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality
                }
                Property::MaximizePowerEfficiency => kVTCompressionPropertyKey_MaximizePowerEfficiency,
                Property::ProfileLevel => kVTCompressionPropertyKey_ProfileLevel,
                Property::ExpectedFrameRate => kVTCompressionPropertyKey_ExpectedFrameRate,
                Property::AverageBitRate => kVTCompressionPropertyKey_AverageBitRate,
                Property::MaxKeyFrameInterval => kVTCompressionPropertyKey_MaxKeyFrameInterval,
            }
        };
        let number;
        let value: &CFType = match value {
            PropertyValue::Bool(value) => CFBoolean::new(value),
            PropertyValue::Number(value) => {
                number = CFNumber::new_i64(value);
                &number
            }
            PropertyValue::Profile(mode) => profile_level(mode),
        };
        let session: &VTSession = &self.session;
        // SAFETY: a compression session is a VTSession, and each property is given the type its
        // header declares.
        unsafe { VTSessionSetProperty(session, key, Some(value)) }
    }

    pub(crate) fn prepare_to_encode_frames(&self) -> i32 {
        // SAFETY: the session is alive.
        unsafe { self.session.prepare_to_encode_frames() }
    }

    /// Submits the picture; returns the status and whether the frame was dropped at once. The
    /// duration is left invalid: a fixed one next to `ExpectedFrameRate` makes Apple Silicon drop
    /// every other frame under low-latency rate control.
    pub(crate) fn encode(
        &self,
        picture: &PixelBuffer,
        frame_index: i64,
        timescale: i32,
        force_keyframe: bool,
        token: usize,
    ) -> (i32, bool) {
        let properties = force_keyframe.then(|| {
            // SAFETY: a constant string the framework exports for the life of the process.
            let key = unsafe { kVTEncodeFrameOptionKey_ForceKeyFrame };
            let yes: &CFType = CFBoolean::new(true);
            CFDictionary::<CFString, CFType>::from_slices(&[key], &[yes])
        });
        let mut flags = VTEncodeInfoFlags::empty();
        let image = picture.submit();
        // SAFETY: the image buffer is alive and no longer written (`submit` sealed it), the session
        // retains it for as long as it reads, the properties hold a boolean, the frame's context is a
        // number nobody follows and the flags point to a live local.
        let status = unsafe {
            self.session.encode_frame(
                image,
                CMTime::new(frame_index, timescale),
                kCMTimeInvalid,
                properties.as_ref().map(|properties| properties.as_opaque()),
                token as *mut c_void,
                &mut flags,
            )
        };
        (status, flags.contains(VTEncodeInfoFlags::FrameDropped))
    }

    /// Returns once every pending frame reached the callback, or the status of the failure.
    pub(crate) fn complete_frames(&self) -> i32 {
        // SAFETY: the session is alive; an invalid time means every frame.
        unsafe { self.session.complete_frames(kCMTimeInvalid) }
    }

    pub(crate) fn invalidate(&mut self) {
        if !std::mem::replace(&mut self.invalidated, true) {
            // SAFETY: the session is alive; the reference is released by drop.
            unsafe { self.session.invalidate() }
        }
    }
}

impl Drop for CompressionSession {
    fn drop(&mut self) {
        self.invalidate();
    }
}

/// Runs on VideoToolbox's thread. A panic stops here: it must not unwind into the framework.
unsafe extern "C-unwind" fn output_callback(
    context: *mut c_void,
    frame_context: *mut c_void,
    status: i32,
    flags: VTEncodeInfoFlags,
    sample: *mut CMSampleBuffer,
) {
    let delivered = catch_unwind(AssertUnwindSafe(|| {
        let Some(handler) = handlers().get(&(context as usize)).cloned() else {
            LOG.debug("video_toolbox_callback_without_session", &[]);
            return;
        };
        // SAFETY: VideoToolbox passes null or a sample buffer that lives until the callback returns,
        // and the borrow does not outlive this closure.
        let sample = unsafe { sample.as_ref() }.map(Sample::new);
        handler(FrameReport {
            token: frame_context as usize,
            status,
            dropped: flags.contains(VTEncodeInfoFlags::FrameDropped),
            sample,
        });
    }));
    if delivered.is_err() {
        LOG.debug("video_toolbox_callback_panicked", &[]);
    }
}
