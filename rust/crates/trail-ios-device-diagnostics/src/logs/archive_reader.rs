//! Turns the tar of a device log archive into `log show --style ndjson` lines, or into a
//! `.logarchive` directory: the host's `tar` and `log` are the only tools that know the format.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::LogBackfillLimits;
use trail_ios_toolchain::{
    SharedCommandExecutor, SimulatorCommand, SubprocessCommandExecutor, TailLineBounds, tar_program,
};
use trail_logging::LogValue;

use crate::IosDeviceToolsLog;

/// The newest raw `log show --style ndjson` lines of an archive, oldest first.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct IosDeviceLogArchiveLines {
    pub retained_lines: Vec<String>,
    /// Lines evicted by the tail bound or over the line-size limit.
    pub discarded_line_count: usize,
}

/// What one read of an archive asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosDeviceLogArchiveQuery {
    /// Limits the read to one process.
    pub process_id: Option<u32>,
    pub max_lines: usize,
    pub max_line_bytes: usize,
    pub standard_error_limit_bytes: usize,
    pub timeout: Duration,
}

/// A seam so providers are tested without the host tools.
#[async_trait]
pub trait IosDeviceLogArchiveReading: Send + Sync {
    /// Unpacks `archive_tar` into `archive`, a `.logarchive` directory it creates.
    async fn unpack(&self, archive_tar: &Path, archive: &Path, timeout: Duration) -> TrailResult<()>;

    /// Unpacks `archive_tar` under `work_directory` and reads it.
    async fn read_lines(
        &self,
        archive_tar: &Path,
        work_directory: &Path,
        query: IosDeviceLogArchiveQuery,
    ) -> TrailResult<IosDeviceLogArchiveLines>;
}

/// `tar` and `log show --archive`, through the subprocess executor.
pub struct HostLogArchiveReader {
    executor: SharedCommandExecutor,
    tar_path: String,
    log_path: String,
}

impl Default for HostLogArchiveReader {
    fn default() -> Self {
        Self::new(Arc::new(SubprocessCommandExecutor))
    }
}

impl HostLogArchiveReader {
    pub fn new(executor: SharedCommandExecutor) -> Self {
        Self { executor, tar_path: tar_program(), log_path: "/usr/bin/log".into() }
    }

    /// Cancellation stays cancellation; a deadline stays a timeout; anything else is a host failure.
    fn told(error: TrailError) -> TrailError {
        if matches!(error.code, TrailErrorCode::Cancelled | TrailErrorCode::Timeout) {
            return error;
        }
        IosDeviceToolsLog::LOGS
            .debug("a host command of the device log backfill failed", &[("error", LogValue::error(&error))]);
        Self::host_failure("Could not read the device log archive.")
    }

    fn host_failure(message: &str) -> TrailError {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
    }
}

#[async_trait]
impl IosDeviceLogArchiveReading for HostLogArchiveReader {
    async fn unpack(&self, archive_tar: &Path, archive: &Path, timeout: Duration) -> TrailResult<()> {
        if let Err(error) = tokio::fs::create_dir_all(archive).await {
            IosDeviceToolsLog::LOGS
                .debug("the log archive directory could not be created", &[("error", LogValue::error(&error))]);
            return Err(Self::host_failure("Could not prepare the device log archive."));
        }
        let command = SimulatorCommand::new(
            &self.tar_path,
            [
                "-xf".to_owned(),
                archive_tar.to_string_lossy().into_owned(),
                "-C".to_owned(),
                archive.to_string_lossy().into_owned(),
            ],
        )
        .output_limit_bytes(64 * 1_024);
        let result = self.executor.run(command, timeout).await.map_err(Self::told)?;
        if !result.termination.succeeded() {
            IosDeviceToolsLog::LOGS.debug(
                "unpacking the device log archive failed",
                &[("stderr", LogValue::private(&result.standard_error))],
            );
            return Err(Self::host_failure("Could not unpack the device log archive."));
        }
        Ok(())
    }

    async fn read_lines(
        &self,
        archive_tar: &Path,
        work_directory: &Path,
        query: IosDeviceLogArchiveQuery,
    ) -> TrailResult<IosDeviceLogArchiveLines> {
        let archive = work_directory.join("device.logarchive");
        self.unpack(archive_tar, &archive, query.timeout).await?;

        let mut arguments: Vec<String> =
            ["show", "--archive", &archive.to_string_lossy(), "--style", "ndjson", "--info", "--debug"]
                .map(str::to_owned)
                .into();
        if let Some(process_id) = query.process_id {
            arguments.extend(["--predicate".to_owned(), format!("processID == {process_id}")]);
        }
        let command = SimulatorCommand::new(&self.log_path, arguments)
            .output_limit_bytes(LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES);
        let bounds = TailLineBounds {
            max_lines: query.max_lines,
            max_line_bytes: query.max_line_bytes,
            stderr_limit_bytes: query.standard_error_limit_bytes,
        };
        let tail = self.executor.run_tail_lines(command, bounds, query.timeout).await.map_err(Self::told)?;
        if !tail.termination.succeeded() {
            IosDeviceToolsLog::LOGS
                .debug("reading the device log archive failed", &[("stderr", LogValue::private(&tail.standard_error))]);
            return Err(Self::host_failure("Could not read the device log archive."));
        }
        if !tail.standard_error.is_empty() {
            IosDeviceToolsLog::LOGS.debug(
                "log show diagnostic on the device log archive",
                &[("stderr", LogValue::private(&tail.standard_error))],
            );
        }
        Ok(IosDeviceLogArchiveLines {
            retained_lines: tail.retained_lines,
            discarded_line_count: tail.discarded_line_count,
        })
    }
}
