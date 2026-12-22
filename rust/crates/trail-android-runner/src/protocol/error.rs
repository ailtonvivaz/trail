//! What can go wrong on the channel.

use std::fmt;

use trail_base::{TrailError, TrailErrorCode};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidRunnerPrivateProtocolError {
    InvalidSecret,
    MalformedFrame,
    FrameTooLarge,
    AuthenticationFailed,
    FieldMismatch { field: &'static str },
    UnexpectedMessage { expected: String, actual: String },
    RequestMismatch,
    RunnerInstanceMismatch,
}

impl fmt::Display for AndroidRunnerPrivateProtocolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSecret => f.write_str("The private Android Runner secret must contain at least 256 bits."),
            Self::MalformedFrame => f.write_str("The private Android Runner frame is malformed."),
            Self::FrameTooLarge => f.write_str("The private Android Runner frame exceeds its size limit."),
            Self::AuthenticationFailed => {
                f.write_str("The private Android Runner handshake could not be authenticated.")
            }
            Self::FieldMismatch { field } => {
                write!(f, "The private Android Runner handshake does not match {field}.")
            }
            Self::UnexpectedMessage { expected, actual } => {
                write!(f, "Expected private Android Runner message {expected}, received {actual}.")
            }
            Self::RequestMismatch => {
                f.write_str("The private Android Runner response does not match its request.")
            }
            Self::RunnerInstanceMismatch => {
                f.write_str("The private Android Runner response came from another Runner instance.")
            }
        }
    }
}

impl std::error::Error for AndroidRunnerPrivateProtocolError {}

impl AndroidRunnerPrivateProtocolError {
    pub fn trail_error(&self) -> TrailError {
        let code = match self {
            Self::InvalidSecret => TrailErrorCode::InvalidArgument,
            Self::AuthenticationFailed => TrailErrorCode::Unauthenticated,
            Self::FieldMismatch { .. } | Self::RunnerInstanceMismatch => TrailErrorCode::RunnerIncompatible,
            Self::MalformedFrame | Self::FrameTooLarge | Self::UnexpectedMessage { .. } | Self::RequestMismatch => {
                TrailErrorCode::ProtocolMismatch
            }
        };
        TrailError::new(code, self.to_string())
    }
}
