//! How a provider reports that a setup step ended unsuccessfully.

use crate::PlatformSetupFailureClass;

/// Cancellation is not one of these: a cancelled `run` is dropped, and the service decides the
/// outcome.
///
/// `detail` is a short tail of the tool's own output for the debug log only (it can name paths and
/// accounts); clients only ever see the class.
#[derive(Debug, Clone, PartialEq, Eq, Hash, thiserror::Error)]
pub enum PlatformSetupRunError {
    #[error("the platform setup step failed ({})", class.as_str())]
    Failed {
        class: PlatformSetupFailureClass,
        detail: String,
    },
}

impl PlatformSetupRunError {
    pub fn failed(class: PlatformSetupFailureClass, detail: impl Into<String>) -> Self {
        Self::Failed {
            class,
            detail: detail.into(),
        }
    }

    pub fn failure_class(&self) -> PlatformSetupFailureClass {
        match self {
            Self::Failed { class, .. } => *class,
        }
    }

    pub fn detail(&self) -> &str {
        match self {
            Self::Failed { detail, .. } => detail,
        }
    }
}

/// Why `PlatformSetupProvider::run` ended without success: the step's tool failed, or Trail itself
/// refused or gave up (a license, a cancellation, a timeout). The service reads both.
#[derive(Debug, Clone, PartialEq, Eq, Hash, thiserror::Error)]
pub enum PlatformSetupRunFailure {
    #[error(transparent)]
    Step(#[from] PlatformSetupRunError),
    #[error(transparent)]
    Trail(#[from] trail_base::TrailError),
}
