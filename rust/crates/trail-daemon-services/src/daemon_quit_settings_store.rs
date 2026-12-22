//! What happens when Trail quits, kept in `quit-settings.json`.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use trail_base::{ChangeSignal, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "quit-settings");

/// What happens to the devices Trail started when Trail quits completely.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum QuitDevicesPolicy {
    Ask,
    ShutDown,
    KeepRunning,
}

impl QuitDevicesPolicy {
    pub const ALL: [Self; 3] = [Self::Ask, Self::ShutDown, Self::KeepRunning];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ask => "ask",
            Self::ShutDown => "shutDown",
            Self::KeepRunning => "keepRunning",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|policy| policy.as_str() == raw)
    }
}

/// What quitting does, one document for the Desktop, the CLI and the MCP.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuitSettings {
    /// True: Quit in Trail Desktop (⌘Q) closes only the Desktop and Trail stays in the menu bar.
    /// False: it quits Trail completely, like Quit Trail Completely in the menu bar.
    pub keep_in_menu_bar: bool,
    pub devices_on_quit: QuitDevicesPolicy,
}

impl Default for QuitSettings {
    fn default() -> Self {
        Self {
            keep_in_menu_bar: true,
            devices_on_quit: QuitDevicesPolicy::Ask,
        }
    }
}

/// Where the daemon keeps [`QuitSettings`]: `quit-settings.json` in its data folder.
///
/// The store owns the read-modify-write; each change is written atomically before the cached copy
/// advances, then `changes()` wakes the `quitSettings` topic. A file Trail cannot read is logged
/// and replaced by the defaults (keep in the menu bar, ask about devices).
pub struct DaemonQuitSettingsStore {
    file: PathBuf,
    signal: ChangeSignal<i64>,
    cached: Mutex<Option<QuitSettings>>,
}

impl DaemonQuitSettingsStore {
    pub fn new(data_directory: &Path) -> Self {
        Self {
            file: data_directory.join("quit-settings.json"),
            signal: ChangeSignal::new(),
            cached: Mutex::new(None),
        }
    }

    fn cached(&self) -> MutexGuard<'_, Option<QuitSettings>> {
        self.cached.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn settings(&self) -> QuitSettings {
        self.current(&mut self.cached())
    }

    fn current(&self, cached: &mut Option<QuitSettings>) -> QuitSettings {
        *cached.get_or_insert_with(|| self.load().unwrap_or_default())
    }

    /// Changes the fields given; `None` leaves a field as it is.
    pub fn change(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<QuitDevicesPolicy>,
    ) -> TrailResult<QuitSettings> {
        if keep_in_menu_bar.is_none() && devices_on_quit.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A quit settings change needs keepInMenuBar or devicesOnQuit.",
            ));
        }
        let mut cached = self.cached();
        let before = self.current(&mut cached);
        let mut updated = before;
        if let Some(keep) = keep_in_menu_bar {
            updated.keep_in_menu_bar = keep;
        }
        if let Some(policy) = devices_on_quit {
            updated.devices_on_quit = policy;
        }
        if updated == before {
            return Ok(updated);
        }
        self.persist(updated)?;
        *cached = Some(updated);
        drop(cached);
        LOG.info(
            "Quit settings changed",
            &[
                ("keepInMenuBar", LogValue::public(updated.keep_in_menu_bar)),
                ("devicesOnQuit", LogValue::public(updated.devices_on_quit.as_str())),
            ],
        );
        self.signal.notify_all();
        Ok(updated)
    }

    /// Yields after each change (latest-only per observer).
    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    fn load(&self) -> Option<QuitSettings> {
        if !self.file.exists() {
            return None;
        }
        let loaded = std::fs::read(&self.file)
            .map_err(|error| LogValue::error(&error))
            .and_then(|data| serde_json::from_slice(&data).map_err(|error| LogValue::error(&error)));
        match loaded {
            Ok(settings) => Some(settings),
            Err(reason) => {
                LOG.warning(
                    "Quit settings could not be read; using the defaults",
                    &[
                        ("path", LogValue::private(self.file.display())),
                        ("reason", reason),
                    ],
                );
                None
            }
        }
    }

    fn persist(&self, settings: QuitSettings) -> TrailResult<()> {
        let failed = |cause: &dyn std::fmt::Display| could_not_save("quit settings", &self.file, cause);
        let data = foundation_json::encode(&settings, Layout::Pretty, Slashes::Escaped).map_err(|e| failed(&e))?;
        crate::atomic_file::write_creating_folder(&self.file, &data).map_err(|e| failed(&e))
    }
}
