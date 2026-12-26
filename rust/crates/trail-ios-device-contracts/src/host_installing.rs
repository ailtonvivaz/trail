//! Installs an app on a physical iPhone or iPad from the Mac, through the host's own tooling
//! (CoreDevice, by way of Xcode's `devicectl`), instead of through the device services Trail opens
//! itself.
//!
//! The seam exists because the command runner lives in a crate this one does not depend on: the
//! daemon, which composes both, injects the implementation.

use std::path::Path;

use async_trait::async_trait;
use trail_base::TrailError;

/// What a failed host install left behind, raw.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceHostInstallFailure {
    /// How the command ended, as text for the log (`exited 1`).
    pub termination: String,
    /// The command's `--json-output` file, when it wrote one.
    pub output_json: Option<Vec<u8>>,
    pub standard_error: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceHostInstallResult {
    Installed,
    /// The host tooling is not installed (no Xcode). Nothing ran.
    Unavailable,
    /// The command ran and reported a failure.
    Failed(IosDeviceHostInstallFailure),
}

/// A host install that started and did not end by itself: the outcome on the device is unknown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceHostInstallInterruption {
    TimedOut,
    Cancelled,
}

/// Why a host install answered no result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosDeviceHostInstallError {
    /// The command had started and was stopped by its time limit or by cancellation (the device may
    /// have received the app).
    Interrupted(IosDeviceHostInstallInterruption),
    /// The command did not start or could not be told apart; told to the person as an unexpected
    /// failure.
    Unexpected(TrailError),
}

impl std::fmt::Display for IosDeviceHostInstallError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Interrupted(IosDeviceHostInstallInterruption::TimedOut) => f.write_str("The install timed out."),
            Self::Interrupted(IosDeviceHostInstallInterruption::Cancelled) => f.write_str("The install was cancelled."),
            Self::Unexpected(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for IosDeviceHostInstallError {}

#[async_trait]
pub trait IosDeviceHostInstalling: Send + Sync {
    /// Installs the `.app` folder or `.ipa` file at `artifact_url` on the device `device_udid`.
    /// `Unavailable` when the host tooling is not there; nothing ran and nothing reached the device.
    async fn install(
        &self,
        artifact_url: &Path,
        device_udid: &str,
    ) -> Result<IosDeviceHostInstallResult, IosDeviceHostInstallError>;
}
