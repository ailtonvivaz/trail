use std::fmt;

use trail_base::{TrailError, TrailErrorCode};
use uuid::Uuid;

use crate::camera_frame_arena::CameraArenaError;
use crate::camera_frame_composer::CameraCompositionError;
use crate::camera_frame_inspector::CameraFrameInspectorError;
use crate::camera_host_catalog::CameraHostAuthorization;

/// What the camera's host side fails with. Its text is what a Camera diagnostic reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosCameraRuntimeError {
    InvalidSource(String),
    HostCameraUnauthorized(CameraHostAuthorization),
    ProducerFailed(String),
    UnknownPreparation(Uuid),
    StalePreparation {
        expected_generation: u64,
        actual_generation: u64,
    },
    RollbackFailed {
        operation: String,
        rollback: String,
    },
    Composition(CameraCompositionError),
    Arena(CameraArenaError),
    Inspector(CameraFrameInspectorError),
    Tool(TrailError),
    /// The caller stopped waiting while a source was being replaced.
    Cancelled,
}

impl IosCameraRuntimeError {
    /// The `errorType` a diagnostic carries.
    pub(crate) fn type_name(&self) -> &'static str {
        match self {
            Self::Composition(_) => "CompositionError",
            Self::Arena(_) => "ArenaError",
            Self::Inspector(_) => "CameraFrameInspectorError",
            Self::Tool(_) => "TrailError",
            Self::Cancelled => "CancellationError",
            _ => "IOSCameraRuntimeError",
        }
    }
}

impl fmt::Display for IosCameraRuntimeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSource(message) => write!(f, "invalidSource(\"{message}\")"),
            Self::HostCameraUnauthorized(authorization) => {
                write!(f, "hostCameraUnauthorized({})", authorization.as_str())
            }
            Self::ProducerFailed(message) => write!(f, "producerFailed(\"{message}\")"),
            Self::UnknownPreparation(id) => write!(f, "unknownPreparation({id})"),
            Self::StalePreparation { expected_generation, actual_generation } => write!(
                f,
                "stalePreparation(expectedGeneration: {expected_generation}, actualGeneration: {actual_generation})"
            ),
            Self::RollbackFailed { operation, rollback } => {
                write!(f, "rollbackFailed(operation: \"{operation}\", rollback: \"{rollback}\")")
            }
            Self::Composition(error) => error.fmt(f),
            Self::Arena(error) => error.fmt(f),
            Self::Inspector(error) => error.fmt(f),
            Self::Tool(error) => error.fmt(f),
            Self::Cancelled => f.write_str("CancellationError()"),
        }
    }
}

impl std::error::Error for IosCameraRuntimeError {}

impl From<CameraCompositionError> for IosCameraRuntimeError {
    fn from(error: CameraCompositionError) -> Self {
        Self::Composition(error)
    }
}

impl From<CameraArenaError> for IosCameraRuntimeError {
    fn from(error: CameraArenaError) -> Self {
        Self::Arena(error)
    }
}

impl From<CameraFrameInspectorError> for IosCameraRuntimeError {
    fn from(error: CameraFrameInspectorError) -> Self {
        Self::Inspector(error)
    }
}

impl From<TrailError> for IosCameraRuntimeError {
    fn from(error: TrailError) -> Self {
        Self::Tool(error)
    }
}

impl From<IosCameraRuntimeError> for TrailError {
    fn from(error: IosCameraRuntimeError) -> Self {
        match error {
            IosCameraRuntimeError::Tool(error) => error,
            other => Self::new(TrailErrorCode::Internal, other.to_string()),
        }
    }
}
