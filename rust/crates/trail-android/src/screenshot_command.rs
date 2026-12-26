//! The byte-oriented host command used for a finite Android screen capture.
//!
//! Independent from [`crate::command::AndroidCommand`]: `adb exec-out` emits a PNG, so converting
//! standard output through a string would corrupt valid image bytes (including NUL and CRLF).

use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt};

use crate::command::mdns_overrides;
use crate::log::{SCREENSHOT as LOG, error_field};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScreenshotCommand {
    pub executable: PathBuf,
    pub arguments: Vec<String>,
    pub standard_output_limit_bytes: usize,
    pub standard_error_limit_bytes: usize,
}

impl AndroidScreenshotCommand {
    pub fn new<S: Into<String>>(
        executable: impl Into<PathBuf>,
        arguments: impl IntoIterator<Item = S>,
        standard_output_limit_bytes: usize,
        standard_error_limit_bytes: usize,
    ) -> Self {
        Self {
            executable: executable.into(),
            arguments: arguments.into_iter().map(Into::into).collect(),
            standard_output_limit_bytes,
            standard_error_limit_bytes,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidScreenshotCommandTermination {
    Exited(i32),
    /// The signal that ended the process; -1 where the host does not say.
    Signaled(i32),
}

impl AndroidScreenshotCommandTermination {
    pub fn succeeded(self) -> bool {
        self == Self::Exited(0)
    }

    pub fn diagnostic_value(self) -> String {
        match self {
            Self::Exited(status) => format!("exited:{status}"),
            Self::Signaled(signal) => format!("signaled:{signal}"),
        }
    }
}

/// Raw command result. Both streams remain binary data for the whole capture path.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScreenshotCommandResult {
    pub termination: AndroidScreenshotCommandTermination,
    pub standard_output: Vec<u8>,
    pub standard_error: Vec<u8>,
    pub standard_output_truncated: bool,
    pub standard_error_truncated: bool,
}

impl AndroidScreenshotCommandResult {
    pub fn new(
        termination: AndroidScreenshotCommandTermination,
        standard_output: impl Into<Vec<u8>>,
        standard_error: impl Into<Vec<u8>>,
    ) -> Self {
        Self {
            termination,
            standard_output: standard_output.into(),
            standard_error: standard_error.into(),
            standard_output_truncated: false,
            standard_error_truncated: false,
        }
    }
}

/// Failures surfaced by the byte-oriented command seam before Runtime error mapping.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, thiserror::Error)]
pub enum AndroidScreenshotCommandExecutionError {
    #[error("invalidOutputLimit")]
    InvalidOutputLimit,
    #[error("timedOut")]
    TimedOut,
    #[error("outputLimitExceeded")]
    OutputLimitExceeded,
    #[error("subprocessFailed")]
    SubprocessFailed,
}

/// Seam for screenshot process execution. Implementations must preserve both streams as bytes and
/// must fail rather than return a truncated standard output.
#[async_trait]
pub trait AndroidScreenshotCommandExecuting: Send + Sync {
    async fn run(
        &self,
        command: AndroidScreenshotCommand,
        timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError>;
}

/// Runs finite adb commands as child processes, killed at the deadline or when the caller stops
/// waiting. A stream past its limit fails the command, so no partial output is ever accepted.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidSubprocessScreenshotCommandExecutor;

#[async_trait]
impl AndroidScreenshotCommandExecuting for AndroidSubprocessScreenshotCommandExecutor {
    async fn run(
        &self,
        command: AndroidScreenshotCommand,
        timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        if command.standard_output_limit_bytes == 0 || command.standard_error_limit_bytes == 0 {
            return Err(AndroidScreenshotCommandExecutionError::InvalidOutputLimit);
        }
        if timeout.is_zero() {
            return Err(AndroidScreenshotCommandExecutionError::TimedOut);
        }
        match tokio::time::timeout(timeout, execute(&command)).await {
            Ok(result) => result,
            Err(_) => Err(AndroidScreenshotCommandExecutionError::TimedOut),
        }
    }
}

async fn execute(
    command: &AndroidScreenshotCommand,
) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
    use AndroidScreenshotCommandExecutionError::SubprocessFailed;
    let mut child = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(mdns_overrides())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|error| {
            LOG.debug("screenshot command not started", &[error_field(&error)]);
            SubprocessFailed
        })?;
    let stdout = child.stdout.take().ok_or(SubprocessFailed)?;
    let stderr = child.stderr.take().ok_or(SubprocessFailed)?;
    let (standard_output, standard_error) = tokio::try_join!(
        read_bounded(stdout, command.standard_output_limit_bytes),
        read_bounded(stderr, command.standard_error_limit_bytes)
    )?;
    let status = child.wait().await.map_err(|error| {
        LOG.debug("screenshot command not awaited", &[error_field(&error)]);
        SubprocessFailed
    })?;
    let termination = match status.code() {
        Some(code) => AndroidScreenshotCommandTermination::Exited(code),
        None => AndroidScreenshotCommandTermination::Signaled(crate::command::signal(status)),
    };
    Ok(AndroidScreenshotCommandResult::new(termination, standard_output, standard_error))
}

async fn read_bounded(
    pipe: impl AsyncRead + Unpin,
    limit: usize,
) -> Result<Vec<u8>, AndroidScreenshotCommandExecutionError> {
    let mut output = Vec::new();
    pipe.take(limit as u64 + 1).read_to_end(&mut output).await.map_err(|error| {
        LOG.debug("screenshot command output not read", &[error_field(&error)]);
        AndroidScreenshotCommandExecutionError::SubprocessFailed
    })?;
    if output.len() > limit {
        return Err(AndroidScreenshotCommandExecutionError::OutputLimitExceeded);
    }
    Ok(output)
}

/// Diagnostics are bounded separately from the image payload and remain binary.
pub const MAXIMUM_STANDARD_ERROR_BYTES: usize = 256 * 1_024;
