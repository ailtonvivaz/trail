use objc2_av_foundation::{AVAuthorizationStatus, AVCaptureDevice, AVMediaTypeVideo};
use trail_ios_toolchain::native::pooled;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CameraAuthorization {
    Authorized,
    NotDetermined,
    Denied,
    /// A state this build does not know.
    Unknown,
}

/// What macOS has on record for the camera. Reading it never shows a prompt.
pub(crate) fn camera_authorization() -> CameraAuthorization {
    pooled(|| {
        // SAFETY: a constant string AVFoundation exports for the life of the process.
        let Some(video) = (unsafe { AVMediaTypeVideo }) else { return CameraAuthorization::Unknown };
        // SAFETY: video is one of the two media types the method accepts.
        match unsafe { AVCaptureDevice::authorizationStatusForMediaType(video) } {
            AVAuthorizationStatus::Authorized => CameraAuthorization::Authorized,
            AVAuthorizationStatus::NotDetermined => CameraAuthorization::NotDetermined,
            AVAuthorizationStatus::Denied | AVAuthorizationStatus::Restricted => CameraAuthorization::Denied,
            _ => CameraAuthorization::Unknown,
        }
    })
}
