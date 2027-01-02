//! Crashes of a Simulator's apps: watched live and read from the host's reports.

mod crash_provider;
mod crash_watcher;
mod diagnostic_reports_scanner;
mod log_signals;
mod started_processes;

pub use crash_watcher::bundle_identifier;
pub use diagnostic_reports_scanner::IosDiagnosticReportsScanner;
#[cfg(test)]
pub(crate) use started_processes::{StartedProcess, StartedProcesses};

pub(crate) static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "crashes");
