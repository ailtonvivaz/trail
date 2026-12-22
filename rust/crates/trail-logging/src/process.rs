//! The logging setup every Trail process does first thing: the same destinations, the same format.

use crate::file_sink::FileLogSink;
use crate::value::reveals_private_values;
use crate::{LogDestination, LogLevel, LogSink, StandardErrorLogSink, add_destination, hash, install, vendor};
use std::path::Path;
use std::sync::{Arc, OnceLock};

/// The Trail process a log file belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LogProcess {
    Daemon,
    Cli,
    Mcp,
}

impl LogProcess {
    /// The file's name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Daemon => "daemon",
            Self::Cli => "cli",
            Self::Mcp => "mcp",
        }
    }
}

/// The lowest level the platform log takes: `TRAIL_LOG_LEVEL`, or `notice`. The log file does not
/// follow it: it always takes `debug`.
pub fn platform_minimum_level() -> LogLevel {
    static LEVEL: OnceLock<LogLevel> = OnceLock::new();
    *LEVEL.get_or_init(|| {
        std::env::var("TRAIL_LOG_LEVEL").ok().and_then(|name| LogLevel::from_name(&name)).unwrap_or(LogLevel::Notice)
    })
}

/// Installs the platform log only. A process that does not know its data folder yet calls this
/// first, so nothing it logs while finding out is lost.
///
/// Where the platform log is not standard error (macOS), `also_standard_error_from` makes a terminal
/// process still tell its user.
pub fn install_platform_log(also_standard_error_from: Option<LogLevel>) {
    let mut destinations = vec![LogDestination::new(platform_sink(), platform_minimum_level())];
    if let Some(level) = also_standard_error_from.filter(|_| cfg!(target_os = "macos")) {
        destinations.push(LogDestination::new(Arc::new(StandardErrorLogSink), level));
    }
    install(destinations);
    vendor::bridge_libraries();
}

/// Adds Trail's log file for `process` in `logs_directory`.
pub fn add_log_file(process: LogProcess, data_directory: &Path, logs_directory: &Path) {
    // Every process of this installation hashes the user's values the same way. The key sits beside
    // `logs/`, never in it, so the diagnostics export never carries it.
    hash::use_installation_key(&data_directory.join("log-hash-key"));
    let sink = FileLogSink::new(
        logs_directory,
        process.as_str(),
        reveals_private_values(),
        FileLogSink::DEFAULT_MAXIMUM_BYTES,
    );
    add_destination(LogDestination::new(Arc::new(sink), LogLevel::Debug));
}

#[cfg(target_os = "macos")]
fn platform_sink() -> Arc<dyn LogSink> {
    Arc::new(unified::UnifiedLogSink::default())
}

#[cfg(not(target_os = "macos"))]
fn platform_sink() -> Arc<dyn LogSink> {
    Arc::new(StandardErrorLogSink)
}

/// macOS's unified log. The line is already redacted, so all of it is public there.
#[cfg(target_os = "macos")]
mod unified {
    use crate::{LogEntry, LogLevel, LogSink, SUBSYSTEM};
    use oslog::{Level, OsLog};
    use std::collections::HashMap;
    use std::sync::Mutex;

    #[derive(Default)]
    pub struct UnifiedLogSink(Mutex<HashMap<String, OsLog>>);

    impl LogSink for UnifiedLogSink {
        fn write(&self, entry: &LogEntry) {
            let mut logs = self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let log = logs.entry(entry.category.clone()).or_insert_with(|| OsLog::new(SUBSYSTEM, &entry.category));
            let level = match entry.level {
                LogLevel::Debug => Level::Debug,
                LogLevel::Info => Level::Info,
                LogLevel::Notice => Level::Default,
                LogLevel::Warning | LogLevel::Error => Level::Error,
                LogLevel::Fault => Level::Fault,
            };
            log.with_level(level, &entry.message);
        }
    }
}
