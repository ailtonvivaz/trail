//! The failure of a client call: the daemon's error as it crossed the wire, or one raised here.

use std::fmt;

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};

pub type TrailClientErrorCode = TrailErrorCode;

/// The correlation id of an error raised before any request reached the daemon.
const CLIENT_CORRELATION_ID: &str = "client";

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailClientError {
    pub code: TrailClientErrorCode,
    pub message: String,
    pub retryable: bool,
    #[serde(rename = "correlationId")]
    pub correlation_id: String,
    pub details: Vec<TrailErrorDetail>,
    pub causes: Vec<TrailClientErrorCode>,
}

pub type TrailClientResult<T> = Result<T, TrailClientError>;

impl TrailClientError {
    pub fn new(code: TrailClientErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retryable: false,
            correlation_id: CLIENT_CORRELATION_ID.to_owned(),
            details: Vec::new(),
            causes: Vec::new(),
        }
    }

    #[must_use]
    pub fn retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }

    #[must_use]
    pub fn detail(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.details.push(TrailErrorDetail::new(key, value));
        self
    }

    #[must_use]
    pub fn cause(mut self, code: TrailClientErrorCode) -> Self {
        self.causes.push(code);
        self
    }

    #[must_use]
    pub fn correlation_id(mut self, correlation_id: impl Into<String>) -> Self {
        self.correlation_id = correlation_id.into();
        self
    }

    /// The value of the first detail with this key.
    pub fn detail_value(&self, key: &str) -> Option<&str> {
        self.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str())
    }
}

/// The wire's code; one this build does not know reads as `internal`.
pub(crate) fn code_from_wire(code: trail_api::ErrorCode) -> TrailClientErrorCode {
    TrailErrorCode::from_raw(code.as_str()).unwrap_or(TrailErrorCode::Internal)
}

impl From<trail_api::TrailError> for TrailClientError {
    fn from(source: trail_api::TrailError) -> Self {
        Self {
            code: code_from_wire(source.code),
            message: source.message,
            retryable: source.retryable,
            correlation_id: source.correlation_id,
            details: source.details.into_iter().map(|d| TrailErrorDetail::new(d.key, d.value)).collect(),
            causes: source.causes.into_iter().map(code_from_wire).collect(),
        }
    }
}

impl From<TrailError> for TrailClientError {
    fn from(source: TrailError) -> Self {
        Self {
            code: source.code,
            message: source.message,
            retryable: source.retryable,
            correlation_id: CLIENT_CORRELATION_ID.to_owned(),
            details: source.details,
            causes: source.causes,
        }
    }
}

impl From<TrailClientError> for TrailError {
    fn from(source: TrailClientError) -> Self {
        Self {
            code: source.code,
            message: source.message,
            retryable: source.retryable,
            details: source.details,
            causes: source.causes,
        }
    }
}

impl fmt::Display for TrailClientError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for TrailClientError {}
