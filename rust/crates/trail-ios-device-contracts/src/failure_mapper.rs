//! Turns a physical-device failure into an actionable diagnostic.

use trail_device::{PhysicalDeviceDiagnostic, SafeDiagnostic};

use crate::IosDeviceServiceFailure;

/// What the caller was doing when the device refused. The same device text means different things.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceFailureContext {
    Install,
    /// Reading app data, attaching, or anything that needs the app to be debuggable.
    AppAccess,
    Other,
}

/// Returns `None` when the failure is not one of the known causes (the caller keeps its generic
/// error). Matching is on the library's error text and the stable codes of Apple's frameworks, never
/// on screen content.
pub struct IosDeviceFailureMapper;

impl IosDeviceFailureMapper {
    pub fn diagnostic(failure: &IosDeviceServiceFailure, context: IosDeviceFailureContext) -> Option<SafeDiagnostic> {
        // Only a device answer carries these causes; unavailable/timeout stay with their own
        // handling.
        match failure {
            IosDeviceServiceFailure::Refused(message) | IosDeviceServiceFailure::Other(message) => {
                Self::map(message, context)
            }
            _ => None,
        }
    }

    pub fn map(message: &str, context: IosDeviceFailureContext) -> Option<SafeDiagnostic> {
        let text = message.to_lowercase();
        if matches_expired(&text) {
            return Some(PhysicalDeviceDiagnostic::ProfileExpired.diagnostic());
        }
        if context == IosDeviceFailureContext::Install && matches_installd_refusal(&text) {
            return Some(PhysicalDeviceDiagnostic::SignatureInvalidForUdid.diagnostic());
        }
        if context == IosDeviceFailureContext::AppAccess && matches_action_error3(&text) {
            return Some(PhysicalDeviceDiagnostic::RequiresDevSignedApp.diagnostic());
        }
        None
    }
}

fn contains_any(text: &str, markers: &[&str]) -> bool {
    markers.iter().any(|marker| text.contains(marker))
}

/// `CoreDevice.ActionError` code 3 ("operation not permitted" for an app that is not
/// `get-task-allow`).
fn matches_action_error3(text: &str) -> bool {
    text.contains("actionerror")
        && contains_any(
            text,
            &[
                "actionerror 3",
                "actionerror code 3",
                "actionerror(3",
                "actionerror error 3",
                "actionerror, code=3",
                "code=3",
                "code: 3",
                "code 3",
            ],
        )
}

/// `installd` (MobileInstallation) refusals about the signature, the profile or the device not being
/// listed.
fn matches_installd_refusal(text: &str) -> bool {
    contains_any(
        text,
        &[
            "applicationverificationfailed",
            "0xe8008015", // a valid provisioning profile for this executable was not found
            "0xe8008012", // the code signature could not be verified
            "0xe800801c", // no code signature found
            "valid provisioning profile for this executable was not found",
            "does not include the device",
            "profile doesn't include the currently connected device",
            "no code signature found",
            "installd",
            "miinstallererrordomain",
        ],
    )
}

fn matches_expired(text: &str) -> bool {
    contains_any(
        text,
        &["profile has expired", "provisioning profile has expired", "profile is expired", "profileexpired"],
    )
}
