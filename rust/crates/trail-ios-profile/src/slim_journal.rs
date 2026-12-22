use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::files::write_atomically;
use crate::{SimulatorLaunchdFailure, SimulatorOverrideMutation};

/// One slim boot Trail started and has not yet undone.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SlimJournalEntry {
    pub udid: String,
    pub runtime_build: String,
    pub mutation: SimulatorOverrideMutation,
    #[serde(with = "iso8601")]
    pub recorded_at: OffsetDateTime,
}

impl SlimJournalEntry {
    pub fn new(
        udid: impl Into<String>,
        runtime_build: impl Into<String>,
        mutation: SimulatorOverrideMutation,
    ) -> Self {
        let now = OffsetDateTime::now_utc();
        Self {
            udid: udid.into(),
            runtime_build: runtime_build.into(),
            mutation,
            // The journal keeps whole seconds.
            recorded_at: now.replace_nanosecond(0).unwrap_or(now),
        }
    }
}

mod iso8601 {
    use serde::{Deserialize, Deserializer, Serializer};
    use time::format_description::well_known::Rfc3339;
    use time::{OffsetDateTime, UtcOffset};

    pub(super) fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
        let utc = date.to_offset(UtcOffset::UTC);
        let text = utc.replace_nanosecond(0).unwrap_or(utc).format(&Rfc3339).map_err(serde::ser::Error::custom)?;
        serializer.serialize_str(&text)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        OffsetDateTime::parse(&text, &Rfc3339).map_err(serde::de::Error::custom)
    }
}

/// The promise that nothing Trail writes into a Simulator outlives Trail.
///
/// A slim boot writes the override store, boots, and then clears the disabled bits from the
/// running `launchd_sim` so the store it rewrites at shutdown is a stock one. Between those two
/// moments the device is the only place that remembers, and a daemon that dies there would leave
/// a Simulator that is also slim in Xcode.
///
/// So the intent goes to disk first and is cleared last. A crash leaves an entry that says more
/// than was done; undoing it is idempotent, so that is the safe direction to be wrong in.
pub struct SlimJournal {
    file: PathBuf,
    lock: Mutex<()>,
}

impl SlimJournal {
    pub fn new(directory: impl AsRef<Path>) -> Self {
        Self { file: directory.as_ref().join("simulator-slim-journal.json"), lock: Mutex::new(()) }
    }

    pub fn file(&self) -> &Path {
        &self.file
    }

    pub fn entries(&self) -> Vec<SlimJournalEntry> {
        let _guard = self.locked();
        self.read_entries()
    }

    pub fn entry(&self, udid: &str) -> Option<SlimJournalEntry> {
        self.entries().into_iter().find(|entry| entry.udid == udid)
    }

    /// Records the intent before the store is written. One entry per device: a second slim boot
    /// of the same device replaces the first, because the store is shared.
    pub fn record(&self, entry: SlimJournalEntry) -> TrailResult<()> {
        let _guard = self.locked();
        let mut entries = self.read_entries();
        entries.retain(|existing| existing.udid != entry.udid);
        entries.push(entry);
        self.write_entries(&entries)
    }

    /// Clears a device's entry once its slim boot has been undone.
    pub fn clear(&self, udid: &str) -> TrailResult<()> {
        let _guard = self.locked();
        let mut entries = self.read_entries();
        let count = entries.len();
        entries.retain(|entry| entry.udid != udid);
        if entries.len() == count {
            return Ok(());
        }
        self.write_entries(&entries)
    }

    fn locked(&self) -> MutexGuard<'_, ()> {
        self.lock.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn read_entries(&self) -> Vec<SlimJournalEntry> {
        if !self.file.exists() {
            return Vec::new();
        }
        let read = || -> Result<Vec<SlimJournalEntry>, Box<dyn std::error::Error>> {
            Ok(serde_json::from_slice(&std::fs::read(&self.file)?)?)
        };
        // A journal that cannot be read never blocks a boot.
        read().unwrap_or_else(|error| {
            LOG.debug(
                "Could not read the slim journal",
                &[("path", LogValue::private(self.file.display())), ("cause", LogValue::private(error))],
            );
            Vec::new()
        })
    }

    fn write_entries(&self, entries: &[SlimJournalEntry]) -> TrailResult<()> {
        let write = || -> Result<(), Box<dyn std::error::Error>> {
            if let Some(directory) = self.file.parent() {
                std::fs::create_dir_all(directory)?;
            }
            write_atomically(&self.file, &serde_json::to_vec_pretty(entries)?)?;
            Ok(())
        };
        write().map_err(|error| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "Could not record the Simulator slim journal.")
                .detail("cause", error.to_string())
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SlimJournalRecoveryOutcome {
    /// The device was booted, so the disabled bits were cleared in the running guest.
    EnabledInRunningGuest,
    /// The device was shut down, so Trail's own entries were taken out of its store.
    RevertedInStore,
    /// Nothing was left to undo.
    AlreadyClean,
    /// The undo did not complete; the entry stays for the next pass.
    Failed,
}

/// What a recovery pass did for one device.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SlimJournalRecovery {
    pub udid: String,
    pub outcome: SlimJournalRecoveryOutcome,
    pub failures: Vec<SimulatorLaunchdFailure>,
}

impl SlimJournalRecovery {
    pub(crate) fn new(udid: &str, outcome: SlimJournalRecoveryOutcome) -> Self {
        Self { udid: udid.to_owned(), outcome, failures: Vec::new() }
    }
}
