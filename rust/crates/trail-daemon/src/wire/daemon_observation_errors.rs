//! The errors of the observation channel.

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode};

/// A protocol version as the observation channel writes it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonObservationVersion {
    pub major: i64,
    pub minor: i64,
}

/// Checks a client identity the channel keeps: not empty, at most 1024 bytes, no surrounding
/// spaces or newlines.
pub fn validate_observation_identity(value: &str, field: &str) -> Result<(), TrailError> {
    if value.is_empty() || value.len() > 1_024 || value != value.trim_matches(is_whitespace_or_newline) {
        return Err(observation_protocol_failure(field));
    }
    Ok(())
}

fn is_whitespace_or_newline(character: char) -> bool {
    character.is_whitespace()
}

pub fn observation_protocol_failure(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, "The observation request is invalid.").detail("field", field)
}

/// What an observation failure tells the client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ObservationFailure {
    Trail(TrailError),
    Cancelled,
    Other(String),
}

impl ObservationFailure {
    /// What kind of error it is, as a log names it.
    pub fn type_name(&self) -> &'static str {
        match self {
            Self::Trail(_) => "TrailError",
            Self::Cancelled => "CancellationError",
            Self::Other(_) => "Error",
        }
    }
}

impl From<TrailError> for ObservationFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

pub fn observation_public_error(failure: ObservationFailure) -> TrailError {
    match failure {
        ObservationFailure::Trail(error) => error,
        ObservationFailure::Cancelled => TrailError::new(TrailErrorCode::Cancelled, "The observation was cancelled."),
        ObservationFailure::Other(_) => {
            TrailError::new(TrailErrorCode::Internal, "The daemon could not stream observations.")
        }
    }
}
