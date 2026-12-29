//! What can go wrong between Trail and an Appium server, and how Trail says it.

use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::SessionComponentFailure;

/// One failed WebDriver request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WebDriverFailure {
    /// The request never reached the server.
    Unreachable,
    /// The request went out and no answer came back.
    NoAnswer { timed_out: bool },
    /// The server answered with an error. `message` has the secrets removed.
    Refused { status: u16, error: String, message: String },
}

impl WebDriverFailure {
    pub(crate) fn refused(status: u16, error: impl Into<String>, message: impl Into<String>) -> Self {
        Self::Refused { status, error: error.into(), message: message.into() }
    }

    /// For a command whose session ended while it waited.
    pub(crate) fn session_gone() -> Self {
        Self::refused(404, "invalid session id", "")
    }

    /// The server has no such session: it ended it.
    pub(crate) fn is_session_gone(&self) -> bool {
        matches!(self, Self::Refused { error, .. } if error == "invalid session id")
    }

    /// The server does not have the command, so nothing ran and another form may be tried.
    pub(crate) fn is_unsupported(&self) -> bool {
        matches!(self, Self::Refused { error, .. }
            if matches!(error.as_str(), "unknown command" | "unknown method" | "unsupported operation"))
    }

    pub(crate) fn is_no_such(&self, what: &str) -> bool {
        matches!(self, Self::Refused { error, .. } if error.strip_prefix("no such ") == Some(what))
    }

    fn server_message(&self) -> &str {
        match self {
            Self::Refused { message, .. } => message,
            _ => "",
        }
    }
}

/// Whether the request could have changed the device. A change is never sent twice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Effect {
    Read,
    Change,
}

/// The error a person or an agent reads for `failure` of `operation`.
pub(crate) fn trail_error(failure: &WebDriverFailure, operation: &str, effect: Effect) -> TrailError {
    let unknown_outcome = || {
        TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            format!(
                "The server did not confirm the {operation}, so it may or may not have happened. Read the screen \
                 before doing it again."
            ),
        )
        .detail("capability", operation)
        // The device is still there: only this request was lost.
        .generation_intact()
    };
    let error = match failure {
        WebDriverFailure::Unreachable => TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The Appium server could not be reached. Check its address and the network.",
        )
        .retryable(true),
        WebDriverFailure::NoAnswer { timed_out } => match effect {
            Effect::Change => return unknown_outcome(),
            Effect::Read => TrailError::new(
                if *timed_out { TrailErrorCode::Timeout } else { TrailErrorCode::HostTransportUnavailable },
                format!("The Appium server did not answer the {operation}."),
            )
            .retryable(true),
        },
        WebDriverFailure::Refused { status: 401 | 403, .. } => TrailError::new(
            TrailErrorCode::Unauthenticated,
            "The Appium server refused the user name or access key. Save the server again with the right ones.",
        ),
        refused if refused.is_unsupported() => return unavailable(operation),
        WebDriverFailure::Refused { error, status, .. } if matches!(error.as_str(), "timeout" | "script timeout") => {
            if effect == Effect::Change {
                return unknown_outcome();
            }
            TrailError::new(TrailErrorCode::Timeout, format!("The {operation} timed out on the server."))
                .retryable(true)
                .detail("status", status.to_string())
        }
        WebDriverFailure::Refused { status, error, .. } => {
            if effect == Effect::Change && *status >= 500 && error == "unknown error" {
                return unknown_outcome();
            }
            let code = match effect {
                Effect::Change => TrailErrorCode::InputUnsupported,
                Effect::Read => TrailErrorCode::HostTransportUnavailable,
            };
            TrailError::new(code, format!("The server refused the {operation}: {}", failure.server_message()))
                .retryable(effect == Effect::Read)
        }
    };
    error.detail("capability", operation).generation_intact()
}

/// The server, or the kind of device, has no way to do `operation`.
pub(crate) fn unavailable(operation: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        format!("The {operation} is not available on this Appium device. Use another way to get there."),
    )
    .detail("capability", operation)
    .generation_intact()
}
