//! What starting a Runner can fail with, before it is mapped to one Trail error.

use std::fmt;

use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::SessionSetupFailure;

use crate::artifact::AndroidRunnerArtifactError;
use crate::installer::AndroidRunnerInstallerError;
use crate::process::AndroidRunnerProcessError;
use crate::process_supervisor::AndroidRunnerExitReason;
use crate::protocol::AndroidRunnerPrivateProtocolError;
use crate::transport::AndroidRunnerTransportError;

#[derive(Debug, Clone, PartialEq)]
pub enum AndroidRunnerLaunchError {
    Trail(TrailError),
    Setup(SessionSetupFailure),
    /// The Runner's process ended before its private channel was ready.
    ExitedBeforeReady {
        exit_reason: AndroidRunnerExitReason,
        error: TrailError,
    },
    Protocol(AndroidRunnerPrivateProtocolError),
    Transport(AndroidRunnerTransportError),
    Process(AndroidRunnerProcessError),
    Artifact(AndroidRunnerArtifactError),
    Installer(AndroidRunnerInstallerError),
}

macro_rules! from_cause {
    ($($cause:ty => $variant:ident),* $(,)?) => {$(
        impl From<$cause> for AndroidRunnerLaunchError {
            fn from(error: $cause) -> Self {
                Self::$variant(error)
            }
        }
    )*};
}

from_cause!(
    TrailError => Trail,
    SessionSetupFailure => Setup,
    AndroidRunnerPrivateProtocolError => Protocol,
    AndroidRunnerTransportError => Transport,
    AndroidRunnerProcessError => Process,
    AndroidRunnerArtifactError => Artifact,
    AndroidRunnerInstallerError => Installer,
);

impl AndroidRunnerLaunchError {
    /// One Trail error for whatever a Runner setup failed with.
    pub fn trail_error(&self) -> TrailError {
        let not_ready = |error_type: &str| {
            TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Runner Session could not become ready.")
                .retryable(true)
                .detail("errorType", error_type)
        };
        match self {
            Self::Trail(error) | Self::ExitedBeforeReady { error, .. } => error.clone(),
            Self::Protocol(error) => error.trail_error(),
            Self::Transport(error) => error.trail_error(),
            Self::Process(error) => error.trail_error(),
            Self::Artifact(error) => error.trail_error(),
            Self::Setup(_) => not_ready("SessionSetupFailure"),
            Self::Installer(_) => not_ready("AndroidRunnerInstallerError"),
        }
    }
}

impl fmt::Display for AndroidRunnerLaunchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Setup(failure) => fmt::Display::fmt(&failure.error, f),
            Self::Installer(error) => fmt::Display::fmt(error, f),
            other => fmt::Display::fmt(&other.trail_error(), f),
        }
    }
}

impl std::error::Error for AndroidRunnerLaunchError {}
