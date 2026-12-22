//! Construction and `std::error` support for the protocol's error types.

use std::fmt;

use crate::{ErrorCode, ErrorDetail, ErrorEnvelope, TrailError};

/// The contract requires a non-empty correlation id; this stands in until one is assigned.
const UNCORRELATED: &str = "unknown";

impl TrailError {
    /// A non-retryable error with no details or causes.
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retryable: false,
            correlation_id: UNCORRELATED.to_owned(),
            details: Vec::new(),
            causes: Vec::new(),
        }
    }

    #[must_use]
    pub fn retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }

    /// Appends a detail; details keep the order they are added in.
    #[must_use]
    pub fn detail(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.details.push(ErrorDetail {
            key: key.into(),
            value: value.into(),
        });
        self
    }

    #[must_use]
    pub fn correlation_id(mut self, correlation_id: impl Into<String>) -> Self {
        self.correlation_id = correlation_id.into();
        self
    }
}

impl From<TrailError> for ErrorEnvelope {
    fn from(error: TrailError) -> Self {
        Self { ok: false, error }
    }
}

impl fmt::Display for TrailError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for TrailError {}
