use std::ptr::NonNull;

use objc2_core_foundation::{CFRetained, CFType};
use objc2_core_video::{CVPixelBuffer, CVPixelBufferCreateWithIOSurface};
use objc2_video_toolbox::{
    VTPixelRotationSession, VTSessionSetProperty, kVTPixelRotationPropertyKey_Rotation, kVTRotation_180,
    kVTRotation_CCW90, kVTRotation_CW90,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::surface::Surface;

/// Turns BGRA surfaces by a fixed number of clockwise quarter turns, on the GPU.
pub struct PixelRotation(CFRetained<VTPixelRotationSession>);

// SAFETY: VideoToolbox sessions may be used from any thread; the owner serializes the calls.
unsafe impl Send for PixelRotation {}
// SAFETY: as above.
unsafe impl Sync for PixelRotation {}

fn failure(message: &str, key: &str, status: i32) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message.to_owned()).detail(key, status.to_string())
}

fn wrap(surface: &Surface) -> TrailResult<CFRetained<CVPixelBuffer>> {
    let mut buffer: *mut CVPixelBuffer = std::ptr::null_mut();
    // SAFETY: the surface is live and the out-pointer is valid.
    let status = unsafe { CVPixelBufferCreateWithIOSurface(None, surface.raw(), None, NonNull::from(&mut buffer)) };
    match NonNull::new(buffer) {
        // SAFETY: a successful create returns a reference the caller owns.
        Some(buffer) if status == 0 => Ok(unsafe { CFRetained::from_raw(buffer) }),
        _ => Err(failure("The iOS Simulator framebuffer could not be wrapped for rotation.", "cvReturn", status)
            .retryable(true)),
    }
}

impl PixelRotation {
    pub fn new(quarter_turns: i64) -> TrailResult<Self> {
        let mut session: *mut VTPixelRotationSession = std::ptr::null_mut();
        // SAFETY: the out-pointer is valid.
        let status = unsafe { VTPixelRotationSession::create(None, NonNull::from(&mut session)) };
        let session = match NonNull::new(session) {
            // SAFETY: a successful create returns a reference the caller owns.
            Some(session) if status == 0 => Self(unsafe { CFRetained::from_raw(session) }),
            _ => {
                return Err(failure(
                    "A pixel rotation session for the screen stream could not be created.",
                    "osStatus",
                    status,
                ));
            }
        };
        // SAFETY: the keys and values are constants the framework exports.
        let status = unsafe {
            let rotation = match quarter_turns {
                1 => kVTRotation_CW90,
                2 => kVTRotation_180,
                _ => kVTRotation_CCW90,
            };
            let object: &CFType = &session.0;
            let value: &CFType = rotation;
            VTSessionSetProperty(object, kVTPixelRotationPropertyKey_Rotation, Some(value))
        };
        if status != 0 {
            return Err(failure("The screen stream's pixel rotation could not be configured.", "osStatus", status));
        }
        Ok(session)
    }

    /// Writes `source`, turned, into `destination`, whose shape is the turned one.
    pub fn rotate(&self, source: &Surface, destination: &Surface) -> TrailResult<()> {
        let source = wrap(source)?;
        let destination = wrap(destination)?;
        // SAFETY: both buffers are live for the call.
        let status = unsafe { self.0.rotate_image(&source, &destination) };
        if status != 0 {
            return Err(failure("The iOS Simulator framebuffer could not be turned upright.", "osStatus", status)
                .retryable(true));
        }
        Ok(())
    }
}

impl Drop for PixelRotation {
    fn drop(&mut self) {
        // SAFETY: the session is not used after this.
        unsafe { self.0.invalidate() };
    }
}
