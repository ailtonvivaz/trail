//! Which toolsets are enabled, kept in `toolsets.json`.

use std::collections::{BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use trail_base::{ChangeSignal, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "toolsets");

/// A group of tools a user can switch on or off; mirrors the client's toolsets.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonToolset {
    Basic,
    Device,
    Inspector,
    ScreenReader,
    LocationCamera,
    Network,
    Logs,
    Capture,
    Advanced,
}

impl DaemonToolset {
    pub const ALL: [Self; 9] = [
        Self::Basic,
        Self::Device,
        Self::Inspector,
        Self::ScreenReader,
        Self::LocationCamera,
        Self::Network,
        Self::Logs,
        Self::Capture,
        Self::Advanced,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Basic => "basic",
            Self::Device => "device",
            Self::Inspector => "inspector",
            Self::ScreenReader => "screen-reader",
            Self::LocationCamera => "location-camera",
            Self::Network => "network",
            Self::Logs => "logs",
            Self::Capture => "capture",
            Self::Advanced => "advanced",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|toolset| toolset.as_str() == raw)
    }
}

/// Which toolsets are enabled in this installation, one document for the Desktop, the CLI and the
/// MCP. `basic` is fixed: always enabled.
///
/// `unknown` holds ids this build does not know (written by a newer build sharing the data folder).
/// They are never enabled here, but they are kept and written back, so an older build's change does
/// not erase a newer build's toolset. On disk both live in the same `enabled` array of ids.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolsetSettings {
    pub enabled: HashSet<DaemonToolset>,
    pub unknown: BTreeSet<String>,
}

impl Default for ToolsetSettings {
    fn default() -> Self {
        Self {
            enabled: HashSet::from([DaemonToolset::Basic]),
            unknown: BTreeSet::new(),
        }
    }
}

impl ToolsetSettings {
    /// Enabled ids in `DaemonToolset::ALL` order.
    pub fn ordered_ids(&self) -> Vec<String> {
        DaemonToolset::ALL
            .into_iter()
            .filter(|toolset| self.enabled.contains(toolset))
            .map(|toolset| toolset.as_str().to_owned())
            .collect()
    }
}

#[derive(Serialize, Deserialize)]
struct Document {
    enabled: Vec<String>,
}

impl Serialize for ToolsetSettings {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut enabled = self.ordered_ids();
        enabled.extend(self.unknown.iter().cloned());
        Document { enabled }.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for ToolsetSettings {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut settings = Self {
            enabled: HashSet::new(),
            unknown: BTreeSet::new(),
        };
        for id in Document::deserialize(deserializer)?.enabled {
            match DaemonToolset::from_raw(&id) {
                Some(toolset) => {
                    settings.enabled.insert(toolset);
                }
                None => {
                    settings.unknown.insert(id);
                }
            }
        }
        Ok(settings)
    }
}

/// Where the daemon keeps [`ToolsetSettings`]: `toolsets.json` in its data folder.
///
/// Same contract as `DaemonQuitSettingsStore`: the store owns the read-modify-write, each change is
/// written atomically before the cached copy advances, then `changes()` wakes the `toolsets` topic.
/// A file Trail cannot read is logged and replaced by the defaults (only `basic`).
pub struct DaemonToolsetsStore {
    file: PathBuf,
    signal: ChangeSignal<i64>,
    cached: Mutex<Option<ToolsetSettings>>,
}

impl DaemonToolsetsStore {
    pub fn new(data_directory: &Path) -> Self {
        Self {
            file: data_directory.join("toolsets.json"),
            signal: ChangeSignal::new(),
            cached: Mutex::new(None),
        }
    }

    fn cached(&self) -> MutexGuard<'_, Option<ToolsetSettings>> {
        self.cached.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn settings(&self) -> ToolsetSettings {
        self.current(&mut self.cached())
    }

    fn current(&self, cached: &mut Option<ToolsetSettings>) -> ToolsetSettings {
        cached.get_or_insert_with(|| self.load().unwrap_or_default()).clone()
    }

    /// Replaces the enabled set by the ids given, forcing `basic` in. An unknown id is refused.
    pub fn replace(&self, ids: &[String]) -> TrailResult<ToolsetSettings> {
        let mut enabled = HashSet::from([DaemonToolset::Basic]);
        for id in ids {
            let Some(toolset) = DaemonToolset::from_raw(id) else {
                let known: Vec<&str> = DaemonToolset::ALL.iter().map(|toolset| toolset.as_str()).collect();
                return Err(TrailError::new(TrailErrorCode::InvalidArgument, format!("Unknown toolset '{id}'."))
                    .detail("toolset", id.clone())
                    .detail("known", known.join(", ")));
            };
            enabled.insert(toolset);
        }
        let mut cached = self.cached();
        let before = self.current(&mut cached);
        // Ids a newer build stored stay as they are: this replacement only speaks for the ids it
        // knows.
        let updated = ToolsetSettings {
            enabled,
            unknown: before.unknown.clone(),
        };
        if updated == before {
            return Ok(updated);
        }
        self.persist(&updated)?;
        *cached = Some(updated.clone());
        drop(cached);
        LOG.info("Toolsets changed", &[("enabledCount", LogValue::public(updated.enabled.len()))]);
        self.signal.notify_all();
        Ok(updated)
    }

    /// Yields after each change (latest-only per observer).
    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    fn load(&self) -> Option<ToolsetSettings> {
        if !self.file.exists() {
            return None;
        }
        let loaded = std::fs::read(&self.file)
            .map_err(|error| LogValue::error(&error))
            .and_then(|data| {
                serde_json::from_slice::<ToolsetSettings>(&data).map_err(|error| LogValue::error(&error))
            });
        match loaded {
            Ok(mut settings) => {
                settings.enabled.insert(DaemonToolset::Basic);
                if !settings.unknown.is_empty() {
                    let unknown: Vec<&str> = settings.unknown.iter().map(String::as_str).collect();
                    LOG.debug(
                        "Toolsets file has ids this build does not know; kept, not enabled",
                        &[
                            ("unknownCount", LogValue::public(unknown.len())),
                            ("unknown", LogValue::private(unknown.join(","))),
                        ],
                    );
                }
                Some(settings)
            }
            Err(reason) => {
                LOG.warning(
                    "Toolsets could not be read; using the defaults",
                    &[("path", LogValue::private(self.file.display())), ("reason", reason)],
                );
                None
            }
        }
    }

    fn persist(&self, settings: &ToolsetSettings) -> TrailResult<()> {
        let failed = |cause: &dyn std::fmt::Display| could_not_save("toolsets", &self.file, cause);
        let data = foundation_json::encode(settings, Layout::Pretty, Slashes::Escaped).map_err(|e| failed(&e))?;
        crate::atomic_file::write_creating_folder(&self.file, &data).map_err(|e| failed(&e))
    }
}
