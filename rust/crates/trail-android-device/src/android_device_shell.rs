//! One script in a device's shell, through the adb server.

use std::time::Duration;

use async_trait::async_trait;
use trail_android::adb::{AdbServerClient, AdbServerError, DEFAULT_SHELL_OUTPUT_LIMIT};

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
