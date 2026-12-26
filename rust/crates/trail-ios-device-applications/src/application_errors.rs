//! The errors of the application operations that do not come from a device call.

use trail_base::{TrailError, TrailErrorCode};
use trail_device::{PhysicalDeviceDiagnostic, SafeDiagnostic};
use trail_ios_device_contracts::IosDeviceFailureContainment;

pub(crate) fn not_installed(application_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::ApplicationNotInstalled,
        format!("{application_id} is not installed on this iPhone."),
    )
    .detail("applicationId", application_id)
}

/// A failure of the device-services install says that Xcode on the Mac makes Trail install through
/// CoreDevice; no other host has it. Only the generic failures get it: a signature or profile
/// diagnostic has its own fix.
pub(crate) fn suggesting_xcode(mut error: TrailError) -> TrailError {
    let generic = error.detail_value("reason").is_some_and(|reason| {
        reason == IosDeviceFailureContainment::SERVICE_LINK_LOST_REASON
            || reason == IosDeviceFailureContainment::DEVICE_REFUSED_REASON
    });
    if generic && cfg!(target_os = "macos") {
        error.message.push_str(
            " Installing through the device's own services can fail where Xcode's installer works: with Xcode \
             installed on this Mac, Trail installs through it. Install Xcode and retry.",
        );
    }
    error
}

/// An artifact or an app the device or the host cannot accept, with the diagnostic's code as
/// `reason`.
pub(crate) fn refusal(diagnostic: SafeDiagnostic) -> TrailError {
    let error = TrailError::new(TrailErrorCode::InvalidArgument, diagnostic.message).detail("reason", diagnostic.code);
    diagnostic.fields.into_iter().fold(error, |error, field| error.detail(field.key, field.value))
}

pub(crate) fn physical_unsupported(capability: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "A physical iPhone offers no channel for this capability.")
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", capability)
}
