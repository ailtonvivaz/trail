//! One script in a device's shell, through the adb server.

use std::time::Duration;

use async_trait::async_trait;
use trail_android::EXECUTOR_CODE;
use trail_android::adb::{AdbServerClient, AdbServerError, DEFAULT_SHELL_OUTPUT_LIMIT};
use trail_base::{TrailError, TrailErrorCode};

#[async_trait]
pub trait AndroidDeviceShellRunning: Send + Sync {
    async fn run(&self, adb_serial: &str, command: &str, timeout: Duration) -> Result<String, AdbServerError>;
}

#[async_trait]
impl AndroidDeviceShellRunning for AdbServerClient {
    async fn run(&self, adb_serial: &str, command: &str, timeout: Duration) -> Result<String, AdbServerError> {
        let output = self.shell_with(adb_serial, command, DEFAULT_SHELL_OUTPUT_LIMIT, timeout).await?;
        Ok(String::from_utf8_lossy(&output).into_owned())
    }
}

/// A script the adb server could not run, as the Trail error its caller returns. The adb error names
/// the script, which can carry the person's data (a place, a text): only its kind travels.
pub(crate) fn shell_failure(error: &AdbServerError, operation: &'static str) -> TrailError {
    let (code, reason) = match error {
        AdbServerError::TimedOut { .. } => (TrailErrorCode::Timeout, "adb_timed_out"),
        AdbServerError::ServerUnavailable { .. } => {
            (TrailErrorCode::HostTransportUnavailable, "adb_server_unavailable")
        }
        AdbServerError::Failed { .. } => (TrailErrorCode::HostTransportUnavailable, "adb_refused"),
        AdbServerError::Closed { .. } => (TrailErrorCode::HostTransportUnavailable, "adb_closed"),
        AdbServerError::ProtocolViolation { .. }
        | AdbServerError::InvalidRequest { .. }
        | AdbServerError::OutputLimitExceeded { .. } => (TrailErrorCode::HostTransportUnavailable, "adb_protocol"),
    };
    TrailError::new(code, "The Android device did not answer over adb.")
        .retryable(true)
        .detail("operation", operation)
        .detail(EXECUTOR_CODE, reason)
}
