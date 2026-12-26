//! Crashes collected on the devices.

use std::path::PathBuf;
use std::time::Duration;

use trail_base::{EventStream, TrailResult};
use trail_daemon_services::{DaemonCrashExport, DaemonCrashFilter};
use trail_diagnostics::{CrashAssemblerChange, CrashReport};

use super::DaemonApplication;

impl DaemonApplication {
    pub fn list_crashes(&self, filter: &DaemonCrashFilter) -> TrailResult<Vec<CrashReport>> {
        self.require_admission()?;
        Ok(self.crashes.monitor().map(|monitor| monitor.reports(filter)).unwrap_or_default())
    }

    /// The report and the folder it is kept in. `wait` waits that long for the system's report of a
    /// crash still provisional.
    pub async fn read_crash(&self, reference: &str, wait: Option<Duration>) -> TrailResult<(CrashReport, PathBuf)> {
        self.require_admission()?;
        let monitor = self.crashes.require_monitor()?;
        let report = monitor.report(reference, wait).await?;
        let folder = monitor.folder(&report.id);
        Ok((report, folder))
    }

    pub fn export_crash(&self, reference: &str, directory: &str) -> TrailResult<DaemonCrashExport> {
        self.require_admission()?;
        self.crashes.require_monitor()?.export(reference, directory)
    }

    /// Every crash as it is created or changes; `None` where no platform watches crashes.
    pub fn observe_crashes(&self) -> Option<EventStream<CrashAssemblerChange>> {
        self.crashes.monitor().map(|monitor| monitor.observe())
    }

    /// Deletes the crashes named by `ids`, or else those `filter` matches.
    pub fn delete_crashes(&self, ids: Option<&[String]>, filter: &DaemonCrashFilter) -> TrailResult<Vec<String>> {
        self.require_admission()?;
        let Some(monitor) = self.crashes.monitor() else { return Ok(Vec::new()) };
        match ids {
            Some(ids) => monitor.delete(ids),
            None => monitor.delete_matching(filter),
        }
    }
}
