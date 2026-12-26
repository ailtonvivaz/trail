//! Crashes of a Simulator's apps: watched live and read from the host's reports.

mod crash_provider;
mod crash_watcher;
mod diagnostic_reports_scanner;
mod log_signals;

pub use crash_watcher::{CRASH_LOG_PREDICATE, bundle_identifier};
pub use diagnostic_reports_scanner::IosDiagnosticReportsScanner;

pub(crate) static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "crashes");
