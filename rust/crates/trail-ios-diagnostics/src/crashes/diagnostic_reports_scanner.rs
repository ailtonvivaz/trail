//! The host folders where ReportCrash writes the crash reports of Simulators, never the device's
//! own `CrashReporter` folder, and the reading of them by device.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use trail_diagnostics::CrashSystemReport;
use trail_ios_shared::IosCrashReportParser;
use trail_logging::LogValue;

use super::LOG;

#[derive(Debug, Clone)]
pub struct IosDiagnosticReportsScanner {
    pub directories: Vec<PathBuf>,
}

impl Default for IosDiagnosticReportsScanner {
    fn default() -> Self {
        let Some(home) = std::env::home_dir() else {
            LOG.debug("No home folder to read crash reports from", &[]);
            return Self::new(Vec::new());
        };
        let reports = home.join("Library/Logs/DiagnosticReports");
        let retired = reports.join("Retired");
        Self::new(vec![reports, retired])
    }
}

impl IosDiagnosticReportsScanner {
    pub fn new(directories: Vec<PathBuf>) -> Self {
        Self { directories }
    }

    /// Every `.ips` file of the folders by name: a report moved to `Retired/` keeps its name.
    pub fn report_files(&self) -> HashMap<String, PathBuf> {
        let suffix = format!(".{}", IosCrashReportParser::FILE_EXTENSION);
        let mut files = HashMap::new();
        for directory in &self.directories {
            let names = std::fs::read_dir(directory).and_then(|entries| {
                entries.map(|entry| entry.map(|entry| entry.file_name())).collect::<std::io::Result<Vec<_>>>()
            });
            match names {
                Ok(names) => {
                    for name in names {
                        let name = name.to_string_lossy().into_owned();
                        if name.ends_with(&suffix) {
                            let path = directory.join(&name);
                            files.entry(name).or_insert(path);
                        }
                    }
                }
                Err(error) => LOG.debug(
                    "Crash report folder unreadable",
                    &[("folder", LogValue::private(directory.display())), ("cause", LogValue::error(&error))],
                ),
            }
        }
        files
    }

    /// The crash reports of the Simulator `udid`, oldest first. A file that does not name the
    /// device is skipped before it is decoded; one that does not decode is logged and skipped.
    pub fn reports(&self, udid: &str) -> Vec<CrashSystemReport> {
        let captured_at = SystemTime::now();
        let mut reports: Vec<CrashSystemReport> =
            self.report_files().values().filter_map(|file| self.read(file, udid, captured_at)).collect();
        reports.sort_by_key(|report| report.occurred_at);
        reports
    }

    /// One report of `udid`; `None` for another device's, one that is no crash or one that cannot
    /// be read.
    pub fn read(&self, file: &Path, udid: &str, captured_at: SystemTime) -> Option<CrashSystemReport> {
        let name = || LogValue::private(file.file_name().unwrap_or_default().to_string_lossy());
        let data = match std::fs::read(file) {
            Ok(data) => data,
            Err(error) => {
                LOG.debug("Crash report unreadable", &[("file", name()), ("cause", LogValue::error(&error))]);
                return None;
            }
        };
        let marker = format!("{}{udid}", IosCrashReportParser::COALITION_PREFIX);
        if !data.windows(marker.len()).any(|window| window == marker.as_bytes()) {
            return None;
        }
        match IosCrashReportParser::new().parse(&data, file, captured_at) {
            Ok(parsed) => (parsed.simulator_udid.as_deref() == Some(udid)).then_some(parsed.report),
            Err(failure) => {
                LOG.debug(
                    "Crash report skipped",
                    &[("file", name()), ("reason", LogValue::private(format_args!("{failure:?}")))],
                );
                None
            }
        }
    }
}
