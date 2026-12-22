use std::path::PathBuf;

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};

use crate::toolchain::IosSimulatorToolchain;

/// Typed toolchain failure. Consumers project it into the [`TrailErrorCode`] their own public
/// contract uses (`input_unsupported` for HID, `capability_unavailable` for the stream).
#[derive(Debug, Clone, PartialEq, Eq, Hash, thiserror::Error)]
#[error("{}", self.message())]
pub enum IosSimulatorToolchainError {
    DeveloperDirectoryUnavailable,
    NotAnXcodeInstallation { developer_directory: PathBuf },
    XcodeVersionUnreadable { developer_directory: PathBuf },
    XcodeTooOld { version: String, developer_directory: PathBuf },
    MacOsTooOld { version: String },
    SimulatorKitMissing { path: PathBuf },
    FrameworkLoadFailed { framework: &'static str, path: PathBuf },
}

impl IosSimulatorToolchainError {
    pub const fn reason(&self) -> &'static str {
        match self {
            Self::DeveloperDirectoryUnavailable => "developer_directory_unavailable",
            Self::NotAnXcodeInstallation { .. } => "not_an_xcode_installation",
            Self::XcodeVersionUnreadable { .. } => "xcode_version_unreadable",
            Self::XcodeTooOld { .. } => "xcode_unsupported",
            Self::MacOsTooOld { .. } => "macos_unsupported",
            Self::SimulatorKitMissing { .. } => "simulator_kit_missing",
            Self::FrameworkLoadFailed { .. } => "framework_load_failed",
        }
    }

    pub fn message(&self) -> String {
        let minimum_xcode = IosSimulatorToolchain::MINIMUM_XCODE_VERSION;
        match self {
            Self::DeveloperDirectoryUnavailable => format!(
                "No active Xcode could be found; install Xcode {minimum_xcode} or newer and select it with xcode-select."
            ),
            Self::NotAnXcodeInstallation { .. } => {
                "The active developer directory is not an Xcode installation.".to_owned()
            }
            Self::XcodeVersionUnreadable { .. } => "The active Xcode version could not be read.".to_owned(),
            Self::XcodeTooOld { version, .. } => format!(
                "Trail requires Xcode {minimum_xcode} or later; the active Xcode is {version}. Select a newer one with xcode-select, or point DEVELOPER_DIR at it."
            ),
            Self::MacOsTooOld { version } => format!(
                "Trail requires macOS {} or later (found {version}).",
                IosSimulatorToolchain::MINIMUM_MAC_OS_VERSION
            ),
            Self::SimulatorKitMissing { .. } => {
                "The selected Xcode does not ship SimulatorKit.framework in either known layout.".to_owned()
            }
            Self::FrameworkLoadFailed { framework, .. } => {
                format!("The private {framework} framework could not be loaded.")
            }
        }
    }

    pub fn details(&self) -> Vec<TrailErrorDetail> {
        let detail = |key: &str, value: String| TrailErrorDetail::new(key, value);
        let mut details = vec![detail("reason", self.reason().to_owned())];
        match self {
            Self::DeveloperDirectoryUnavailable => {}
            Self::NotAnXcodeInstallation { developer_directory }
            | Self::XcodeVersionUnreadable { developer_directory } => {
                details.push(detail("developerDirectory", developer_directory.display().to_string()));
            }
            Self::XcodeTooOld { version, developer_directory } => {
                details.push(detail("xcodeVersion", version.clone()));
                details.push(detail("requiredXcodeVersion", IosSimulatorToolchain::MINIMUM_XCODE_VERSION.to_string()));
                details.push(detail("developerDirectory", developer_directory.display().to_string()));
            }
            Self::MacOsTooOld { version } => {
                details.push(detail("macOSVersion", version.clone()));
                details.push(detail("requiredMacOSVersion", IosSimulatorToolchain::MINIMUM_MAC_OS_VERSION.to_string()));
            }
            Self::SimulatorKitMissing { path } => details.push(detail("path", path.display().to_string())),
            Self::FrameworkLoadFailed { framework, path } => {
                details.push(detail("framework", (*framework).to_owned()));
                details.push(detail("path", path.display().to_string()));
            }
        }
        details
    }

    pub fn trail_error(&self, code: TrailErrorCode) -> TrailError {
        TrailError { details: self.details(), ..TrailError::new(code, self.message()) }
    }
}
