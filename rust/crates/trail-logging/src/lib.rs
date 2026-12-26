//! Trail's one logging front end.
//!
//! Every Trail process logs through [`Logger`]: the daemon, the CLI and the MCP server. A line has a
//! category of the form `area.topic`, a level, a message written in the source and named fields
//! whose values each state their privacy ([`LogValue`]). Where it goes is decided by the
//! destinations the process installs, each with its own minimum level: the log file takes
//! everything from `debug`, the platform log from `notice`.
//!
//! ```
//! use trail_logging::{Area, LogValue, Logger};
//! static LOG: Logger = Logger::new(Area::Runtime, "session");
//! LOG.notice("Session retiring", &[("reason", LogValue::public("closed"))]);
//! ```
//!
//! Levels: `debug` is step by step, and the context of an error that was caught and tolerated;
//! `info` is expected lifecycle detail; `notice` a state change support needs to see; `warning`
//! degraded and recovered; `error` an operation that failed and whose caller got an error; `fault`
//! an invariant that broke, a bug in Trail.
//!
//! Until a process installs its destinations nothing is written: a test, a benchmark or a tool that
//! links Trail does not start printing because something deep inside logged.

#![deny(unsafe_code)]

mod file_sink;
mod hash;
mod line;
mod process;
mod value;
mod vendor;

pub use file_sink::{FileLogSink, is_revealing_file_name, log_file_name};
pub use hash::{digest as log_hash_digest, use_installation_key};
pub use line::{format_line, level_of_line, timestamp};
pub use process::{LogProcess, add_log_file, install_platform_log, platform_minimum_level};
pub use value::{LogSafe, LogValue, reveals_private_values, with_reveals};

use std::io::Write;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, RwLock};
use std::time::SystemTime;

/// The one subsystem of every Trail log line. Lowercase on purpose: the predicates that read it are
/// case sensitive.
pub const SUBSYSTEM: &str = "app.vivaz.trail";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(u8)]
pub enum LogLevel {
    Debug,
    Info,
    Notice,
    Warning,
    Error,
    Fault,
}

impl LogLevel {
    pub const ALL: [Self; 6] = [Self::Debug, Self::Info, Self::Notice, Self::Warning, Self::Error, Self::Fault];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Debug => "debug",
            Self::Info => "info",
            Self::Notice => "notice",
            Self::Warning => "warning",
            Self::Error => "error",
            Self::Fault => "fault",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|level| level.name().eq_ignore_ascii_case(name))
    }
}

/// The part of Trail a category belongs to, so one predicate on the area finds everything a layer
/// said.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Area {
    /// Sessions, slots, actions, synchronization.
    Runtime,
    /// Bootstrap, transport, wire, stores.
    Daemon,
    /// The iOS adapters and their tools.
    Ios,
    /// The Android adapters, their control channels and their tools.
    Android,
    /// Platform-neutral tool support.
    Tools,
    /// Scenario files and their Runs.
    Workspace,
    Media,
    /// Build identity and the data folder.
    Install,
    /// Daemon lifecycle and the wire client.
    Client,
    Cli,
    Mcp,
    /// Diagnostics export.
    Diagnostics,
    /// A third-party library.
    Vendor,
}

impl Area {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Runtime => "runtime",
            Self::Daemon => "daemon",
            Self::Ios => "ios",
            Self::Android => "android",
            Self::Tools => "tools",
            Self::Workspace => "workspace",
            Self::Media => "media",
            Self::Install => "install",
            Self::Client => "client",
            Self::Cli => "cli",
            Self::Mcp => "mcp",
            Self::Diagnostics => "diagnostics",
            Self::Vendor => "vendor",
        }
    }
}

/// One line on its way to the sinks, already redacted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogEntry {
    pub date: SystemTime,
    pub level: LogLevel,
    pub category: String,
    pub message: String,
}

/// Where a built log line goes.
pub trait LogSink: Send + Sync {
    fn write(&self, entry: &LogEntry);
}

/// A sink and the lowest level it takes.
#[derive(Clone)]
pub struct LogDestination {
    pub sink: Arc<dyn LogSink>,
    pub minimum_level: LogLevel,
}

impl LogDestination {
    pub fn new(sink: Arc<dyn LogSink>, minimum_level: LogLevel) -> Self {
        Self { sink, minimum_level }
    }
}

/// `notice [category] message` on standard error: every host has one, and a terminal and CI both
/// capture it.
#[derive(Debug, Clone, Copy, Default)]
pub struct StandardErrorLogSink;

impl LogSink for StandardErrorLogSink {
    fn write(&self, entry: &LogEntry) {
        // Standard error closed: there is nowhere left to say so.
        let _ = writeln!(std::io::stderr(), "{} [{}] {}", entry.level.name(), entry.category, entry.message);
    }
}

const SILENT: u8 = u8::MAX;
static DESTINATIONS: RwLock<Vec<LogDestination>> = RwLock::new(Vec::new());
/// The lowest minimum of the installed destinations, read on every call without a lock.
static THRESHOLD: AtomicU8 = AtomicU8::new(SILENT);

/// Installs this process's destinations, replacing any installed before.
pub fn install(destinations: Vec<LogDestination>) {
    change_destinations(|current| *current = destinations);
}

/// Adds a destination to the ones already installed.
pub fn add_destination(destination: LogDestination) {
    change_destinations(|current| current.push(destination));
}

fn change_destinations(change: impl FnOnce(&mut Vec<LogDestination>)) {
    let mut current = DESTINATIONS.write().unwrap_or_else(std::sync::PoisonError::into_inner);
    change(&mut current);
    // Under the lock, so two concurrent changes cannot leave a threshold that is too high.
    let threshold = current.iter().map(|destination| destination.minimum_level as u8).min().unwrap_or(SILENT);
    THRESHOLD.store(threshold, Ordering::Relaxed);
}

/// Whether a line at `level` would reach any destination. A call site that has to do real work to
/// describe something asks first.
pub fn is_enabled(level: LogLevel) -> bool {
    level as u8 >= THRESHOLD.load(Ordering::Relaxed)
}

/// A named field. The key is written in the source.
pub type LogField = (&'static str, LogValue);

/// A named logger. Keep one per category in a `static`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Logger {
    area: Area,
    topic: &'static str,
}

impl Logger {
    /// `topic` is lowercase words joined by hyphens; a dot nests it (`network.proxy`). Empty when
    /// the area has nothing finer to say.
    pub const fn new(area: Area, topic: &'static str) -> Self {
        Self { area, topic }
    }

    /// `area.topic`.
    pub fn category(&self) -> String {
        if self.topic.is_empty() {
            self.area.as_str().to_owned()
        } else {
            format!("{}.{}", self.area.as_str(), self.topic)
        }
    }

    pub fn debug(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Debug, message, fields);
    }

    pub fn info(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Info, message, fields);
    }

    pub fn notice(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Notice, message, fields);
    }

    pub fn warning(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Warning, message, fields);
    }

    pub fn error(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Error, message, fields);
    }

    pub fn fault(&self, message: &'static str, fields: &[LogField]) {
        self.log(LogLevel::Fault, message, fields);
    }

    pub fn log(&self, level: LogLevel, message: &'static str, fields: &[LogField]) {
        if !is_enabled(level) {
            return;
        }
        let entry = LogEntry {
            date: SystemTime::now(),
            level,
            category: self.category(),
            message: with_fields(message, fields),
        };
        // Cloned out of the lock: a sink may be slow, or log.
        let destinations = DESTINATIONS.read().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        for destination in destinations.iter().filter(|destination| level >= destination.minimum_level) {
            destination.sink.write(&entry);
        }
    }
}

/// ` key=value` for each field after the message; a value with a space or a quote is quoted.
fn with_fields(message: &str, fields: &[LogField]) -> String {
    let mut line = message.to_owned();
    for (key, value) in fields {
        let text = value.as_str();
        line.push(' ');
        line.push_str(key);
        line.push('=');
        if text.is_empty() || text.contains([' ', '"', '\n', '\r']) {
            line.push('"');
            for character in text.chars() {
                match character {
                    '"' => line.push_str("\\\""),
                    '\\' => line.push_str("\\\\"),
                    '\n' => line.push_str("\\n"),
                    '\r' => line.push_str("\\r"),
                    other => line.push(other),
                }
            }
            line.push('"');
        } else {
            line.push_str(text);
        }
    }
    line
}
