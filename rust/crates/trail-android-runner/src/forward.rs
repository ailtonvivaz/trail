//! The `adb forward` that reaches the Runner's device-local port.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandRunner};
use trail_base::TrailErrorCode;
use trail_logging::LogValue;
use trail_runtime::{CleanupFailure, SessionTeardownReport};

use crate::connection::LOG;
use crate::error::RunnerResult;
use crate::transport::AndroidRunnerTransportError;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidRunnerForwardLease {
    pub serial: String,
    pub local_port: u16,
    pub guest_port: u16,
}

#[async_trait]
pub trait AndroidRunnerForwardControlling: Send + Sync {
    async fn open(&self, serial: &str, guest_port: u16, timeout: Duration) -> RunnerResult<AndroidRunnerForwardLease>;

    async fn close(&self, lease: &AndroidRunnerForwardLease, timeout: Duration) -> SessionTeardownReport;
}

pub struct AndroidRunnerADBForwardController<R> {
    adb_path: PathBuf,
    runner: Arc<R>,
}

impl<R: CommandRunner> AndroidRunnerADBForwardController<R> {
    pub fn new(adb_path: impl Into<PathBuf>, runner: Arc<R>) -> Self {
        Self { adb_path: adb_path.into(), runner }
    }

    fn command(&self, arguments: &[&str], output_limit_bytes: usize) -> AndroidCommand {
        let mut command = AndroidCommand::new(self.adb_path.clone(), arguments.iter().copied());
        command.output_limit_bytes = output_limit_bytes;
        command
    }
}

#[async_trait]
impl<R: CommandRunner> AndroidRunnerForwardControlling for AndroidRunnerADBForwardController<R> {
    async fn open(&self, serial: &str, guest_port: u16, timeout: Duration) -> RunnerResult<AndroidRunnerForwardLease> {
        if serial.is_empty() {
            return Err(AndroidRunnerTransportError::InvalidConfiguration { field: "serial" }.into());
        }
        if guest_port == 0 {
            return Err(AndroidRunnerTransportError::InvalidConfiguration { field: "guestPort" }.into());
        }
        let guest = format!("tcp:{guest_port}");
        let command = self.command(&["-s", serial, "forward", "tcp:0", &guest], 64 * 1024);
        let result = self.runner.run(command, timeout).await.map_err(|_| AndroidRunnerTransportError::ForwardFailed)?;
        if !result.termination.succeeded() {
            return Err(AndroidRunnerTransportError::ForwardFailed.into());
        }
        let local_port = result
            .standard_output
            .trim()
            .parse::<u16>()
            .ok()
            .filter(|&port| port != 0)
            .ok_or(AndroidRunnerTransportError::InvalidForwardPort)?;
        Ok(AndroidRunnerForwardLease { serial: serial.to_owned(), local_port, guest_port })
    }

    async fn close(&self, lease: &AndroidRunnerForwardLease, timeout: Duration) -> SessionTeardownReport {
        let mut failures = Vec::new();
        let local = format!("tcp:{}", lease.local_port);
        let removal = self.command(&["-s", &lease.serial, "forward", "--remove", &local], 64 * 1024);
        match self.runner.run(removal, timeout).await {
            Ok(removal) if removal.termination.succeeded() => {}
            Ok(removal) => {
                log_refusal("forward --remove", &removal.standard_error);
                failures.push(cleanup_failure("ADB did not confirm removal of the Android Runner forward."));
            }
            Err(error) => {
                log_refusal("forward --remove", &error);
                failures.push(cleanup_failure("Removal of the Android Runner forward failed."));
            }
        }

        let listing = self.command(&["forward", "--list"], 256 * 1024);
        match self.runner.run(listing, timeout).await {
            Ok(listing) if listing.termination.succeeded() => {
                // adb drops every forward when the device's adbd restarts, and then refuses to
                // remove this one: a forward that is not listed is gone, whatever the removal said.
                if !contains(lease, &listing.standard_output) {
                    return SessionTeardownReport::clean();
                }
                failures.push(cleanup_failure("The Android Runner forward remained after teardown."));
                SessionTeardownReport::new(false, failures)
            }
            Ok(listing) => {
                log_refusal("forward --list", &listing.standard_error);
                failures.push(cleanup_failure("ADB could not verify removal of the Android Runner forward."));
                SessionTeardownReport::new(false, failures)
            }
            Err(error) => {
                log_refusal("forward --list", &error);
                failures.push(cleanup_failure("Verification of Android Runner forward removal failed."));
                SessionTeardownReport::new(false, failures)
            }
        }
    }
}

/// Any transport holding the local port counts: adb drops a vanished transport's forwards, so
/// absence must not depend on the serial the lease was opened with.
fn contains(lease: &AndroidRunnerForwardLease, listing: &str) -> bool {
    let local = format!("tcp:{}", lease.local_port);
    listing.lines().any(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        fields.len() >= 3 && fields[1] == local
    })
}

fn log_refusal(command: &'static str, reason: &dyn std::fmt::Display) {
    LOG.debug(
        "adb did not answer a forward cleanup",
        &[("command", LogValue::public(command)), ("reason", LogValue::private(reason))],
    );
}

fn cleanup_failure(message: &str) -> CleanupFailure {
    CleanupFailure::new("android-runner-adb-forward", TrailErrorCode::HostTransportUnavailable, message)
}
