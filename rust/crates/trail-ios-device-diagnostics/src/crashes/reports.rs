//! The crash reports of the device. After an exit nobody asked for, `SystemCrashLogs` is read with a
//! bounded, backing-off wait: a reading under a signal, not a poll. History is the names newer than
//! the saved cursor, oldest first.

use std::cmp::Ordering;
use std::fs::{self, Permissions};
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::{Arc, LazyLock, Weak};
use std::time::Duration;

use regex::Regex;
use tokio_util::sync::CancellationToken;
use trail_application::InstalledApplication;
use trail_base::{Buffering, event_stream};
use trail_diagnostics::{CrashDiscovery, CrashEvidence, CrashSystemReport};
use trail_ios_device_contracts::{IosDeviceFileDomain, IosDeviceServiceFailure, IosDeviceServices, IosDeviceUdid};
use trail_ios_shared::{IosCrashReportFailure, IosCrashReportParser};
use trail_logging::LogValue;

use super::cursor::private_directory;
use super::watcher::{IosDeviceCrashPause, Tracked};
use crate::{IosDeviceCrashConfiguration, IosDeviceCrashWatch, IosDeviceCrashWatcher, IosDeviceToolsLog};

static STAMP: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"(\d{4}-\d{2}-\d{2}-\d{6})(?:[-.][^/]*)?\.ips$").ok());

fn file_name(name: &str) -> &str {
    Path::new(name).file_name().and_then(|file| file.to_str()).unwrap_or(name)
}

impl IosDeviceCrashWatcher {
    /// After an exit: looks for the report after each configured delay until one of this process
    /// shows up.
    pub(super) async fn read_reports(
        watcher: Weak<Self>,
        stop: CancellationToken,
        pause: IosDeviceCrashPause,
        delays: Vec<Duration>,
        process: Tracked,
        pid: u32,
    ) {
        for delay in delays {
            tokio::select! {
                biased;
                () = stop.cancelled() => return,
                () = pause(delay) => {}
            }
            let Some(watcher) = watcher.upgrade() else {
                return;
            };
            if watcher.state().stopped {
                return;
            }
            match watcher.emit_new_reports(CrashDiscovery::Live).await {
                Ok(found) => {
                    let of_this_process = found.iter().any(|report| {
                        report.pid == Some(pid.cast_signed())
                            || report.application_id.as_deref() == Some(process.application_id.as_str())
                    });
                    if of_this_process {
                        return;
                    }
                }
                Err(error) => IosDeviceToolsLog::CRASHES.debug(
                    "crash report read failed",
                    &[("device", LogValue::id(&watcher.udid)), ("error", LogValue::error(&error))],
                ),
            }
        }
    }

    /// Reads every report name not seen yet and tells the crashes among them.
    pub async fn emit_new_reports(
        self: &Arc<Self>,
        discovery: CrashDiscovery,
    ) -> Result<Vec<CrashSystemReport>, IosDeviceServiceFailure> {
        let names = self.report_names().await?;
        let mut fresh: Vec<&String> = {
            let state = self.state();
            names.iter().filter(|name| !state.seen_reports.contains(*name)).collect()
        };
        if fresh.is_empty() {
            return Ok(Vec::new());
        }
        fresh.sort_by(|lhs, rhs| Self::ordered_by_stamp(lhs, rhs));
        let mut reports = Vec::new();
        for name in fresh {
            self.state().seen_reports.insert(name.clone());
            if let Some(report) = self.read_report(name).await {
                self.events.send(Ok(CrashEvidence::SystemReport(Box::new(report.clone()), discovery)));
                reports.push(report);
            }
        }
        self.save_cursor(&names);
        Ok(reports)
    }

    pub(super) async fn report_names(&self) -> Result<Vec<String>, IosDeviceServiceFailure> {
        let suffix = format!(".{}", IosCrashReportParser::FILE_EXTENSION);
        let mut names = self.services.list_files(&IosDeviceFileDomain::SystemCrashLogs, "").await?;
        names.retain(|name| name.ends_with(&suffix));
        Ok(names)
    }

    /// Pulls and parses one report; `None` (logged) when it is not a crash of a process or cannot be
    /// read.
    async fn read_report(&self, name: &str) -> Option<CrashSystemReport> {
        // The identifier names a directory on the Mac: only a path-safe one may.
        if !IosDeviceUdid::is_path_safe(&self.udid) {
            IosDeviceToolsLog::CRASHES.debug(
                "device report not pulled: identifier is not a safe path component",
                &[("device", LogValue::id(&self.udid))],
            );
            return None;
        }
        let root = &self.configuration.reports_directory;
        let directory = root.join(&self.udid);
        let destination = directory.join(file_name(name));
        // Crash reports are device data: 0700 folders, 0600 files, like the rest of the daemon
        // state.
        if let Err(error) = private_directory(root).and_then(|()| private_directory(&directory)) {
            return self.unreadable(&error);
        }
        if let Err(error) = self.services.pull_file(&IosDeviceFileDomain::SystemCrashLogs, name, &destination).await {
            return self.unreadable(&error);
        }
        let data = match Self::private_contents(&destination).await {
            Ok(data) => data,
            Err(error) => return self.unreadable(&error),
        };
        match IosCrashReportParser::new().parse(&data, &destination, (self.now)()) {
            Ok(parsed) => Some(parsed.report),
            Err(failure) => {
                // Not a crash of a process (jetsam, stackshot) or not a report: nothing to keep.
                self.skipped(&failure, &destination);
                None
            }
        }
    }

    async fn private_contents(file: &Path) -> io::Result<Vec<u8>> {
        fs::set_permissions(file, Permissions::from_mode(0o600))?;
        tokio::fs::read(file).await
    }

    fn skipped(&self, failure: &IosCrashReportFailure, destination: &Path) {
        IosDeviceToolsLog::CRASHES.debug(
            "device report skipped",
            &[("device", LogValue::id(&self.udid)), ("failure", LogValue::private(failure))],
        );
        if let Err(error) = fs::remove_file(destination) {
            IosDeviceToolsLog::CRASHES
                .debug("a skipped device report was not removed", &[("error", LogValue::error(&error))]);
        }
    }

    fn unreadable<E: std::error::Error + 'static>(&self, error: &E) -> Option<CrashSystemReport> {
        IosDeviceToolsLog::CRASHES.debug(
            "device report unreadable",
            &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(error))],
        );
        None
    }

    /// Reports newer than the cursor, oldest first; moves the cursor.
    pub async fn history(self: &Arc<Self>) -> Result<Vec<CrashSystemReport>, IosDeviceServiceFailure> {
        let names = self.report_names().await?;
        let cursor = self.configuration.cursors.cursor(&self.udid);
        let mut candidates: Vec<&String> = names
            .iter()
            .filter(|name| match (&cursor, Self::stamp(name)) {
                (Some(cursor), Some(stamp)) => stamp > *cursor,
                _ => true,
            })
            .collect();
        candidates.sort_by(|lhs, rhs| Self::ordered_by_stamp(lhs, rhs));
        if cursor.is_none() {
            let excess = candidates.len().saturating_sub(self.configuration.first_history_limit);
            candidates.drain(..excess);
        }
        let mut reports = Vec::new();
        for name in candidates {
            if let Some(report) = self.read_report(name).await {
                reports.push(report);
            }
        }
        self.save_cursor(&names);
        reports.sort_by_key(|report| report.occurred_at);
        Ok(reports)
    }

    fn save_cursor(&self, names: &[String]) {
        let Some(newest) = names.iter().filter_map(|name| Self::stamp(name)).max() else {
            return;
        };
        if self.configuration.cursors.cursor(&self.udid).is_some_and(|saved| saved >= newest) {
            return;
        }
        self.configuration.cursors.save(&newest, &self.udid);
    }

    pub fn stamp(name: &str) -> Option<String> {
        let captures = STAMP.as_ref()?.captures(file_name(name))?;
        captures.get(1).map(|stamp| stamp.as_str().to_owned())
    }

    /// Oldest first; a name without a stamp sorts before the stamped ones.
    pub fn ordered_by_stamp(lhs: &str, rhs: &str) -> Ordering {
        (Self::stamp(lhs).unwrap_or_default(), lhs).cmp(&(Self::stamp(rhs).unwrap_or_default(), rhs))
    }

    /// A one-off history read, with no live reading.
    pub async fn read_history(
        udid: &str,
        services: Arc<dyn IosDeviceServices>,
        applications: Vec<InstalledApplication>,
        configuration: IosDeviceCrashConfiguration,
    ) -> Result<Vec<CrashSystemReport>, IosDeviceServiceFailure> {
        let (events, _unread) = event_stream(Buffering::Unbounded);
        let mut watch = IosDeviceCrashWatch::new(udid, services, configuration, events);
        watch.applications = applications;
        Self::new(watch).history().await
    }
}
