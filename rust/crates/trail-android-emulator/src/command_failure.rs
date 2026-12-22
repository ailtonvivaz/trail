//! A host command that could not run, as the Trail error its caller returns.

use trail_android::DisplayReadError;
use trail_android::command::{CommandError, CommandErrorKind};
use trail_base::{TrailError, TrailErrorCode};

/// `error` as a Trail error naming `operation`: a deadline is `timeout`, a command that could not
/// run is `host_transport_unavailable` (both retryable), a command built wrong is `internal`. The
/// runner's own code travels as `executorCode`.
pub(crate) fn command_failure(error: &CommandError, operation: &'static str) -> TrailError {
    let (code, retryable) = match error.kind {
        CommandErrorKind::TimedOut => (TrailErrorCode::Timeout, true),
        CommandErrorKind::SubprocessFailed => (TrailErrorCode::HostTransportUnavailable, true),
        CommandErrorKind::InvalidOutputLimit | CommandErrorKind::InvalidEnvironmentKey => {
            (TrailErrorCode::Internal, false)
        }
    };
    TrailError::new(code, error.message)
        .retryable(retryable)
        .detail("operation", operation)
        .detail("executorCode", error.code())
}

/// A failed display read as the Trail error its caller returns.
pub(crate) fn display_read_error(error: DisplayReadError) -> TrailError {
    match error {
        DisplayReadError::Command(error) => command_failure(&error, "android-display-geometry"),
        DisplayReadError::Trail(error) => error,
    }
}
