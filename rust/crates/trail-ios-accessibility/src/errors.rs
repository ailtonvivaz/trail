//! The failures of the host accessibility bridge.

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};

/// Every way the bridge itself can be unavailable: retryable, told apart by its diagnostic.
pub(crate) fn unavailable(message: impl Into<String>, code: &str, fields: Vec<TrailErrorDetail>) -> TrailError {
    let mut details = vec![TrailErrorDetail::new("diagnostic", code)];
    details.extend(fields);
    TrailError { details, ..TrailError::new(TrailErrorCode::CapabilityUnavailable, message).retryable(true) }
}

pub(crate) fn selector_unavailable(selector: &str) -> TrailError {
    unavailable(
        "The active Xcode changed a required accessibility selector.",
        "ios_accessibility_selector_unavailable",
        vec![TrailErrorDetail::new("selector", selector)],
    )
}

/// `description` is what CoreSimulator said went wrong, when it said.
pub(crate) fn native_failure(description: Option<String>, operation: &str) -> TrailError {
    unavailable(
        format!("The iOS Simulator could not {operation}."),
        "ios_accessibility_native_failure",
        description.into_iter().map(|text| TrailErrorDetail::new("nativeError", text)).collect(),
    )
}
