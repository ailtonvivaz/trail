//! Every way an operation on the Runner fails, and the public error each one becomes.

use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::SessionSetupFailure;

use crate::protocol::AndroidRunnerPrivateProtocolError;
use crate::request_gate::AndroidRunnerRequestGateError;
use crate::transport::AndroidRunnerTransportError;

#[derive(Debug, Clone, PartialEq)]
pub enum AndroidRunnerError {
    Protocol(AndroidRunnerPrivateProtocolError),
    Transport(AndroidRunnerTransportError),
    Gate(AndroidRunnerRequestGateError),
    Trail(TrailError),
}

pub(crate) type RunnerResult<T> = Result<T, AndroidRunnerError>;

impl AndroidRunnerError {
    pub fn trail_error(&self) -> TrailError {
        match self {
            Self::Protocol(error) => error.trail_error(),
            Self::Transport(error) => error.trail_error(),
            Self::Gate(error) => error.trail_error(),
            Self::Trail(error) => error.clone(),
        }
    }
}

impl std::fmt::Display for AndroidRunnerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Protocol(error) => error.fmt(f),
            Self::Transport(error) => error.fmt(f),
            Self::Gate(error) => f.write_str(&error.trail_error().message),
            Self::Trail(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for AndroidRunnerError {}

impl From<AndroidRunnerPrivateProtocolError> for AndroidRunnerError {
    fn from(error: AndroidRunnerPrivateProtocolError) -> Self {
        Self::Protocol(error)
    }
}

impl From<AndroidRunnerTransportError> for AndroidRunnerError {
    fn from(error: AndroidRunnerTransportError) -> Self {
        Self::Transport(error)
    }
}

impl From<AndroidRunnerRequestGateError> for AndroidRunnerError {
    fn from(error: AndroidRunnerRequestGateError) -> Self {
        Self::Gate(error)
    }
}

impl From<TrailError> for AndroidRunnerError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl From<SessionSetupFailure> for AndroidRunnerError {
    fn from(failure: SessionSetupFailure) -> Self {
        Self::Trail(failure.error)
    }
}

/// The public error of a failed operation that the channel itself cannot explain further.
pub(crate) fn cancelled_error(operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The Android Runner operation was cancelled.")
        .detail("operation", operation)
}
