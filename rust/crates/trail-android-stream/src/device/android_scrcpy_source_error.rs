//! What can end a scrcpy producer, before it becomes the error a client sees.

use trail_base::{TrailError, TrailErrorCode};

use super::android_h264_annex_b_converter::AndroidH264AnnexBConversionError;
use super::android_scrcpy_process::AndroidScrcpyProcessError;
use super::android_scrcpy_protocol::AndroidScrcpyProtocolError;
use super::android_scrcpy_server_artifact::AndroidScrcpyServerArtifactError;

#[derive(Debug, Clone, thiserror::Error)]
pub enum AndroidScrcpySourceError {
    #[error(transparent)]
    Trail(#[from] TrailError),
    #[error(transparent)]
    Protocol(#[from] AndroidScrcpyProtocolError),
    #[error(transparent)]
    Conversion(#[from] AndroidH264AnnexBConversionError),
    #[error(transparent)]
    Process(#[from] AndroidScrcpyProcessError),
    #[error(transparent)]
    Artifact(#[from] AndroidScrcpyServerArtifactError),
    #[error("{0}")]
    Transport(String),
}

impl From<std::io::Error> for AndroidScrcpySourceError {
    fn from(error: std::io::Error) -> Self {
        Self::Transport(error.to_string())
    }
}

impl AndroidScrcpySourceError {
    /// A `TrailError` stays as it is; anything else is reported under `message`.
    pub fn into_trail_error(self, message: &str) -> TrailError {
        match self {
            Self::Trail(error) => error,
            Self::Protocol(_) | Self::Conversion(_) => TrailError::new(TrailErrorCode::ProtocolMismatch, message),
            Self::Process(_) | Self::Artifact(_) | Self::Transport(_) => {
                TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
            }
        }
    }
}
