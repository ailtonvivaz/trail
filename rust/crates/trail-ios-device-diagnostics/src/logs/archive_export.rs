//! The explicit export of the device's log archive: the device builds a `.logarchive` (over half a
//! minute and hundreds of MB on a phone with days of log), and Trail unpacks it into a directory the
//! caller names. It is the only place that asks the device for the archive; a backfill never does.

use std::fs::{self, DirBuilder, Permissions};
use std::io;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use async_trait::async_trait;
use trail_base::task::OnDrop;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{LogArchiveExportPayload, LogArchiveExportRequest, LogArchiveExportToolProvider, dates};
use trail_ios_device_contracts::{IosDeviceLogsConnection, IosDeviceServiceFailure};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use crate::{IosDeviceDiagnosticsProvider, IosDeviceLogsErrors, IosDeviceToolCall, IosDeviceToolsLog};

#[async_trait]
impl LogArchiveExportToolProvider<ToolSessionContext> for IosDeviceDiagnosticsProvider {
    async fn export_log_archive(
        &self,
        request: &LogArchiveExportRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogArchiveExportPayload> {
        self.require_ios_device(context)?;

        let started = Instant::now();
        let device_id = context.device_id();
        let destination = PathBuf::from(&request.destination_directory);
        let requested_at = (self.now)();
        let since = request.lookback_seconds.map_or(SystemTime::UNIX_EPOCH, |seconds| {
            requested_at
                .checked_sub(Duration::from_secs(u64::try_from(seconds).unwrap_or(0)))
                .unwrap_or(SystemTime::UNIX_EPOCH)
        });

        let archive = Self::create_private_directories(&destination)
            .map_err(|error| export_host_failure(&error, "destination", device_id))
            .and_then(|()| Self::available_archive_url(&destination, device_id, requested_at))?;

        let work_directory = std::env::temp_dir().join(format!("trail-ios-device-log-export-{}", uuid::Uuid::new_v4()));
        Self::create_private_directories(&work_directory)
            .map_err(|error| export_host_failure(&error, "work directory", device_id))?;
        let _work = OnDrop::new(|| remove_directory(&work_directory, "the device log export work directory"));

        let tar = work_directory.join("device-log-archive.tar");
        let size_limit = self.policy.log_export_size_limit_bytes;
        let destination_tar = tar.clone();
        let bytes =
            IosDeviceToolCall::logs(context, "log export", |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                Self::export_archive(connection.as_ref(), since, &destination_tar, size_limit).await
            })
            .await?;

        // A half-unpacked archive is not an export: it must not stay where the caller will look.
        let partial = OnDrop::new(|| remove_directory(&archive, "a partly unpacked device log archive"));
        self.archive_reader.unpack(&tar, &archive, self.policy.log_export_command_timeout).await?;
        Self::restrict_permissions(&archive).map_err(|error| {
            IosDeviceToolsLog::LOGS
                .debug("the log archive permissions could not be restricted", &[("error", LogValue::error(&error))]);
            IosDeviceLogsErrors::trail_error(&IosDeviceServiceFailure::Other("Error".into()), "log export", device_id)
        })?;
        partial.disarm();
        Ok(LogArchiveExportPayload {
            path: archive.to_string_lossy().into_owned(),
            bytes,
            duration_milliseconds: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        })
    }
}

impl IosDeviceDiagnosticsProvider {
    /// `<directory>/device-<udid>-<UTC time>.logarchive`, numbered when that name is taken: an export
    /// never replaces an earlier one.
    pub fn available_archive_url(directory: &Path, device_id: &DeviceId, date: SystemTime) -> TrailResult<PathBuf> {
        // Whole seconds, with `-` where a time has `:`.
        let mut stamp = dates::format(date).replace(':', "-");
        if let Some(fraction) = stamp.find('.') {
            stamp.truncate(fraction);
            stamp.push('Z');
        }
        let base = format!("device-{}-{stamp}", device_id.native_identifier());
        for attempt in 0..100 {
            let name = if attempt == 0 { base.clone() } else { format!("{base}-{}", attempt + 1) };
            let candidate = directory.join(format!("{name}.logarchive"));
            if !candidate.exists() {
                return Ok(candidate);
            }
        }
        Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The log archive destination already holds too many exports of this moment.",
        )
        .detail("field", "destinationDirectory"))
    }

    /// Creates `directory` and any missing parent with mode 0700; a directory that already exists
    /// keeps its mode (the destination itself is the caller's choice).
    pub fn create_private_directories(directory: &Path) -> io::Result<()> {
        let missing: Vec<&Path> = directory.ancestors().take_while(|path| !path.exists()).collect();
        for path in missing.into_iter().rev() {
            DirBuilder::new().mode(0o700).create(path)?;
        }
        Ok(())
    }

    /// Owner-only modes on the unpacked archive: 0700 for directories, 0600 for files (the device's
    /// logs are private to the user that exported them, whatever the tar recorded). A symbolic link
    /// is left alone: changing its mode would follow it out of the archive.
    pub fn restrict_permissions(archive: &Path) -> io::Result<()> {
        fs::set_permissions(archive, Permissions::from_mode(0o700))?;
        let mut folders = vec![archive.to_path_buf()];
        while let Some(folder) = folders.pop() {
            for entry in fs::read_dir(folder)? {
                let entry = entry?;
                let kind = entry.file_type()?;
                if kind.is_symlink() {
                    continue;
                }
                let mode = if kind.is_dir() { 0o700 } else { 0o600 };
                fs::set_permissions(entry.path(), Permissions::from_mode(mode))?;
                if kind.is_dir() {
                    folders.push(entry.path());
                }
            }
        }
        Ok(())
    }
}

fn export_host_failure(error: &io::Error, step: &str, device_id: &DeviceId) -> TrailError {
    IosDeviceToolsLog::LOGS.debug(
        "the device log export could not prepare its files",
        &[
            ("device", LogValue::id(device_id.as_str())),
            ("step", LogValue::private(step)),
            ("error", LogValue::error(error)),
        ],
    );
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not prepare the log archive export.")
        .detail("step", step)
}

fn remove_directory(directory: &Path, what: &str) {
    if let Err(error) = fs::remove_dir_all(directory) {
        IosDeviceToolsLog::LOGS.debug(
            "a device log directory was not removed",
            &[("what", LogValue::private(what)), ("error", LogValue::error(&error))],
        );
    }
}
