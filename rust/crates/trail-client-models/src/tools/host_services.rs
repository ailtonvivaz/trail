//! The services only the local daemon serves, and how a client without them refuses.

use crate::{TrailClientError, TrailClientErrorCode, TrailErrorDetail};

/// The operation needs the host services of the local daemon and the client reaches a remote one.
pub fn unsupported_on_remote_client() -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::CapabilityUnavailable,
        "This client reaches a remote daemon, which does not carry this operation.",
    )
    .with_details(vec![TrailErrorDetail::new(
        "reason",
        "unsupported_on_remote_client",
    )])
}
