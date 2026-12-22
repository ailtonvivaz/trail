//! Where the history cursor of each device is kept between daemon runs: the stamp of the newest
//! crash-log file name already read, so `history` lists names and pulls only the newer ones (the
//! device keeps well over a thousand files). Also how the crash evidence is stored and paced.

use std::collections::HashMap;
use std::fs::{self, DirBuilder, OpenOptions, Permissions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_ios_device_contracts::IosDeviceUdid;
use trail_logging::LogValue;

use crate::IosDeviceToolsLog;

pub trait IosDeviceCrashCursorStore: Send + Sync {
    fn cursor(&self, udid: &str) -> Option<String>;
    fn save(&self, cursor: &str, udid: &str);
}

/// Creates `directory` and its missing parents, owner-only.
pub(crate) fn private_directory(directory: &Path) -> io::Result<()> {
    DirBuilder::new().recursive(true).mode(0o700).create(directory)?;
    fs::set_permissions(directory, Permissions::from_mode(0o700))
}

/// One small text file per device under `directory`. A failed read or write is logged and only costs
/// a re-read of the newest reports.
pub struct FileIosDeviceCrashCursorStore {
    directory: PathBuf,
}

impl FileIosDeviceCrashCursorStore {
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self { directory: directory.into() }
    }

    /// `None` (logged) when `udid` is not a safe path component: the identifier comes from outside
    /// the process.
    fn file(&self, udid: &str) -> Option<PathBuf> {
        if !IosDeviceUdid::is_path_safe(udid) {
            IosDeviceToolsLog::CRASHES.debug(
                "crash cursor skipped: identifier is not a safe path component",
                &[("device", LogValue::id(udid))],
            );
            return None;
        }
        Some(self.directory.join(format!("{udid}.crash-cursor")))
    }

    fn write(&self, file: &Path, cursor: &str) -> io::Result<()> {
        private_directory(&self.directory)?;
        // Written beside and renamed over, so a reader never sees half a cursor.
        let partial = file.with_extension(format!("crash-cursor.{}", uuid::Uuid::new_v4()));
        let written = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&partial)
            .and_then(|mut handle| handle.write_all(cursor.as_bytes()))
            .and_then(|()| fs::set_permissions(&partial, Permissions::from_mode(0o600)))
            .and_then(|()| fs::rename(&partial, file));
        if written.is_err()
            && let Err(error) = fs::remove_file(&partial)
        {
            IosDeviceToolsLog::CRASHES
                .debug("a partial crash cursor was not removed", &[("error", LogValue::error(&error))]);
        }
        written
    }
}

impl IosDeviceCrashCursorStore for FileIosDeviceCrashCursorStore {
    fn cursor(&self, udid: &str) -> Option<String> {
        let file = self.file(udid)?;
        match fs::read_to_string(file) {
            Ok(text) => Some(text.trim().to_owned()).filter(|text| !text.is_empty()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => {
                IosDeviceToolsLog::CRASHES.debug(
                    "crash cursor unreadable",
                    &[("device", LogValue::id(udid)), ("error", LogValue::error(&error))],
                );
                None
            }
        }
    }

    fn save(&self, cursor: &str, udid: &str) {
        let Some(file) = self.file(udid) else {
            return;
        };
        if let Err(error) = self.write(&file, cursor) {
            IosDeviceToolsLog::CRASHES
                .debug("crash cursor not saved", &[("device", LogValue::id(udid)), ("error", LogValue::error(&error))]);
        }
    }
}

/// In memory, for tests.
#[derive(Default)]
pub struct MemoryIosDeviceCrashCursorStore {
    values: Mutex<HashMap<String, String>>,
}

impl MemoryIosDeviceCrashCursorStore {
    pub fn new() -> Self {
        Self::default()
    }

    fn values(&self) -> MutexGuard<'_, HashMap<String, String>> {
        self.values.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl IosDeviceCrashCursorStore for MemoryIosDeviceCrashCursorStore {
    fn cursor(&self, udid: &str) -> Option<String> {
        self.values().get(udid).cloned()
    }

    fn save(&self, cursor: &str, udid: &str) {
        self.values().insert(udid.to_owned(), cursor.to_owned());
    }
}

/// Where the device's crash evidence is stored on the Mac and how it is paced.
#[derive(Clone)]
pub struct IosDeviceCrashConfiguration {
    /// Pulled `.ips` files stay here: the crash collection copies them when it takes the report in.
    pub reports_directory: PathBuf,
    pub cursors: Arc<dyn IosDeviceCrashCursorStore>,
    /// With no cursor yet, how many of the newest reports `history` reads.
    pub first_history_limit: usize,
    /// After a process exit: when the report is looked for (backing off), not polled.
    pub report_read_delays: Vec<Duration>,
    /// How long an event that asks for a process-list re-reading (Trail acted, a process ended)
    /// waits to coalesce with the ones that follow it. Not an interval: with no event nothing is
    /// read.
    pub discovery_debounce: Duration,
    /// The shortest time between two re-readings of the process list (trailing edge: a cue inside it
    /// waits for its end). A launch with its pid needs no reading.
    pub minimum_rescan_interval: Duration,
    /// The most processes whose termination is watched at once (one service connection each): the
    /// app under test and the apps Trail opened.
    pub maximum_monitored_processes: usize,
}

impl IosDeviceCrashConfiguration {
    /// The history cursors are kept in the same directory as the reports.
    pub fn new(reports_directory: impl Into<PathBuf>) -> Self {
        let reports_directory = reports_directory.into();
        Self {
            cursors: Arc::new(FileIosDeviceCrashCursorStore::new(reports_directory.clone())),
            reports_directory,
            first_history_limit: 50,
            report_read_delays: [2, 4, 8, 16].map(Duration::from_secs).into(),
            discovery_debounce: Duration::from_secs(1),
            minimum_rescan_interval: Duration::from_secs(15),
            maximum_monitored_processes: 4,
        }
    }
}
