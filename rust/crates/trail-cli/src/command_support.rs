//! What several commands do the same way.

use trail_base::TrailErrorDetail;
use trail_client::{
    TrailClientError, TrailClientErrorCode, TrailClientIdentity, TrailClientResult,
    session_device_selector,
};

use crate::environment::CommandEnvironment;

/// The selector of the device a command acts on: `--device`, else the session's default.
pub(crate) fn select_device(explicit: Option<&str>, environment: &dyn CommandEnvironment) -> TrailClientResult<String> {
    if environment
        .variable("TRAIL_SESSION_ID")
        .is_some_and(|session| !TrailClientIdentity::is_valid_session_id(&session))
    {
        return Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "TRAIL_SESSION_ID must contain 1–64 ASCII letters, digits, dots, underscores or hyphens.",
        ));
    }
    session_device_selector(
        explicit,
        environment.variable("TRAIL_DEVICE").as_deref(),
        environment.client_instance_id().as_deref(),
        "--device",
    )
}

/// The refusal of an effect the person has not said yes to.
pub(crate) fn confirmation_required(message: &str, effect: &str, summary: impl Into<String>) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, message);
    error.details =
        vec![TrailErrorDetail::new("effect", effect), TrailErrorDetail::new("summary", summary.into())];
    error
}
