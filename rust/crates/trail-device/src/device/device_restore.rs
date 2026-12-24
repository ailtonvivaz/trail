//! What Trail changed on a device, kept until it is put back.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex, OnceLock};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::{
    DeviceId, RuntimeDeadlineOutcome, SharedClock, TrailError, TrailResult, runtime_deadline, with_runtime_deadline,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::DeviceSessionConnection;

use crate::{DiagnosticField, SafeDiagnostic};

static LOG: Logger = Logger::new(Area::Runtime, "device-restore");

/// What one change touched, stable across daemon runs: "clipboard.text", "location.simulation",
/// "accessibility.<setting>" (iPhone), "android.accessibility.<setting>" (Android),
/// "screenReader.voiceOver", "screenReader.talkback". A platform defines the keys it records next to
/// its own restorer; a key nothing records does not belong here. The raw value is stable wire and
/// on-disk format.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct DeviceRestoreKey(pub std::borrow::Cow<'static, str>);

impl DeviceRestoreKey {
    pub const CLIPBOARD_TEXT: Self = Self::from_static("clipboard.text");
    pub const LOCATION_SIMULATION: Self = Self::from_static("location.simulation");
    pub const ACCESSIBILITY_REDUCE_MOTION: Self = Self::from_static("accessibility.reduceMotion");
    pub const SCREEN_READER_VOICE_OVER: Self = Self::from_static("screenReader.voiceOver");
    pub const SCREEN_READER_TALK_BACK: Self = Self::from_static("screenReader.talkback");

    pub const fn from_static(raw: &'static str) -> Self {
        Self(std::borrow::Cow::Borrowed(raw))
    }

    pub fn new(raw: impl Into<String>) -> Self {
        Self(std::borrow::Cow::Owned(raw.into()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

string_enum! {
    pub enum DeviceRestoreLifetime {
        /// Undone when the Session that changed it ends (the default).
        Session = "session",
        /// Kept across Sessions of this daemon; undone when the daemon stops (TalkBack the user
        /// turned on).
        Daemon = "daemon",
    }
}

/// The value the device had before Trail changed it, written BEFORE the change.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceRestoreEntry {
    pub key: DeviceRestoreKey,
    /// The platform's own value (e.g. `AndroidTalkBackSettings`) as JSON; the core never reads it.
    #[serde(with = "base64_bytes")]
    pub original: Vec<u8>,
    pub lifetime: DeviceRestoreLifetime,
    /// `DeviceRestoreProcess::owner` of the daemon that made the change.
    pub owner: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    #[serde(rename = "recordedAt", with = "milliseconds_since_1970")]
    pub recorded_at: OffsetDateTime,
}

mod base64_bytes {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        STANDARD.decode(String::deserialize(deserializer)?).map_err(serde::de::Error::custom)
    }
}

mod milliseconds_since_1970 {
    use serde::{Deserialize, Deserializer, Serializer};
    use time::OffsetDateTime;

    pub fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
        let nanoseconds = date.unix_timestamp_nanos();
        if nanoseconds % 1_000_000 == 0 {
            serializer.serialize_i64(i64::try_from(nanoseconds / 1_000_000).map_err(serde::ser::Error::custom)?)
        } else {
            serializer.serialize_f64(nanoseconds as f64 / 1_000_000.0)
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
        let milliseconds = f64::deserialize(deserializer)?;
        OffsetDateTime::from_unix_timestamp_nanos((milliseconds * 1_000_000.0) as i128)
            .map_err(serde::de::Error::custom)
    }
}

pub struct DeviceRestoreProcess;

impl DeviceRestoreProcess {
    /// This daemon process (UUID, lower-cased).
    pub fn owner() -> &'static str {
        static OWNER: OnceLock<String> = OnceLock::new();
        OWNER.get_or_init(|| uuid::Uuid::new_v4().hyphenated().to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeviceRestoreMoment {
    /// A new Session is ready: entries of another process (dead daemon) and `Session` entries of an
    /// earlier Session of this process (its undo failed or the device vanished).
    Acquisition { session_id: String },
    /// The Session ends: its `Session` entries.
    SessionEnd { session_id: String },
    /// The daemon stops: every entry of this process.
    RuntimeShutdown,
}

impl DeviceRestoreMoment {
    pub fn applies(&self, entry: &DeviceRestoreEntry) -> bool {
        self.applies_to(entry, DeviceRestoreProcess::owner())
    }

    /// The same rule with the process identity given, so a test can play a dead daemon's entries.
    pub fn applies_to(&self, entry: &DeviceRestoreEntry, process_owner: &str) -> bool {
        let ours = entry.owner == process_owner;
        match self {
            Self::Acquisition { session_id } => {
                !ours || (entry.lifetime == DeviceRestoreLifetime::Session && &entry.session_id != session_id)
            }
            Self::SessionEnd { session_id } => {
                ours && entry.lifetime == DeviceRestoreLifetime::Session && &entry.session_id == session_id
            }
            Self::RuntimeShutdown => ours,
        }
    }
}

pub trait DeviceRestoreLedger: Send + Sync {
    /// Keeps the FIRST original when the key already has an entry: a second change never overwrites
    /// what the device had.
    fn record(&self, entry: DeviceRestoreEntry, device_id: &DeviceId) -> TrailResult<()>;
    fn entries(&self, device_id: &DeviceId) -> TrailResult<Vec<DeviceRestoreEntry>>;
    fn remove(&self, key: &DeviceRestoreKey, device_id: &DeviceId) -> TrailResult<()>;
}

/// Offered by a `DeviceSessionConnection` that can undo what its platform changes.
#[async_trait]
pub trait DeviceRestoring: DeviceSessionConnection {
    /// Writes `entry.original` back. Fails when it could not; the entry then stays.
    async fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()>;

    /// Whether closing the connection now would undo something a client asked for that has no entry
    /// in the ledger (the rotation of an Android phone, which keeps a journal of its own).
    fn undoes_changes_of_its_own(&self) -> bool {
        false
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DeviceRestoreReport {
    pub restored: Vec<DeviceRestoreKey>,
    /// Left in the ledger; surfaced as `restore_pending` in the device diagnostic.
    pub pending: BTreeMap<DeviceRestoreKey, SafeDiagnostic>,
}

/// A ledger that lives as long as the process: tests, and a daemon without a data directory.
#[derive(Default)]
pub struct InMemoryDeviceRestoreLedger {
    state: Mutex<HashMap<DeviceId, Vec<DeviceRestoreEntry>>>,
}

impl InMemoryDeviceRestoreLedger {
    pub fn new() -> Self {
        Self::default()
    }
}

impl DeviceRestoreLedger for InMemoryDeviceRestoreLedger {
    fn record(&self, entry: DeviceRestoreEntry, device_id: &DeviceId) -> TrailResult<()> {
        let mut state = crate::locked(&self.state);
        let entries = state.entry(device_id.clone()).or_default();
        if !entries.iter().any(|existing| existing.key == entry.key) {
            entries.push(entry);
        }
        Ok(())
    }

    fn entries(&self, device_id: &DeviceId) -> TrailResult<Vec<DeviceRestoreEntry>> {
        Ok(crate::locked(&self.state).get(device_id).cloned().unwrap_or_default())
    }

    fn remove(&self, key: &DeviceRestoreKey, device_id: &DeviceId) -> TrailResult<()> {
        let mut state = crate::locked(&self.state);
        if let Some(entries) = state.get_mut(device_id) {
            entries.retain(|entry| &entry.key != key);
            if entries.is_empty() {
                state.remove(device_id);
            }
        }
        Ok(())
    }
}

/// Runs the ledger of one device at the three moments the Runtime owns (acquisition, end of the
/// Session, daemon shutdown), the same for every platform. The platform decides what is recorded and
/// how it is undone (`DeviceRestoring`); this only walks the ledger. Best effort and bounded: a
/// failure is logged and the entry stays for the next moment.
pub struct DeviceRestoreCoordinator {
    pub device_id: DeviceId,
    pub ledger: Arc<dyn DeviceRestoreLedger>,
    clock: SharedClock,
    entry_deadline_nanoseconds: u64,
    process_owner: String,
    pending: Mutex<BTreeMap<DeviceRestoreKey, SafeDiagnostic>>,
}

impl DeviceRestoreCoordinator {
    pub fn new(
        device_id: DeviceId,
        ledger: Arc<dyn DeviceRestoreLedger>,
        clock: SharedClock,
        entry_deadline_nanoseconds: u64,
    ) -> Self {
        Self::with_process_owner(device_id, ledger, clock, entry_deadline_nanoseconds, DeviceRestoreProcess::owner())
    }

    pub fn with_process_owner(
        device_id: DeviceId,
        ledger: Arc<dyn DeviceRestoreLedger>,
        clock: SharedClock,
        entry_deadline_nanoseconds: u64,
        process_owner: impl Into<String>,
    ) -> Self {
        Self {
            device_id,
            ledger,
            clock,
            entry_deadline_nanoseconds,
            process_owner: process_owner.into(),
            pending: Mutex::default(),
        }
    }

    /// What is left in the ledger after the last run (`restore_pending`), most recent state only.
    pub fn pending_diagnostics(&self) -> Vec<SafeDiagnostic> {
        crate::locked(&self.pending).values().cloned().collect()
    }

    pub async fn apply(
        &self,
        moment: DeviceRestoreMoment,
        connection: Arc<dyn DeviceRestoring>,
    ) -> DeviceRestoreReport {
        let entries = match self.ledger.entries(&self.device_id) {
            Ok(entries) => entries,
            Err(error) => {
                self.log_unreadable_ledger(&error);
                return DeviceRestoreReport::default();
            }
        };

        let mut report = DeviceRestoreReport::default();
        // The newest change is undone first.
        let mut due: Vec<_> =
            entries.into_iter().filter(|entry| moment.applies_to(entry, &self.process_owner)).collect();
        due.sort_by_key(|entry| std::cmp::Reverse(entry.recorded_at));
        for entry in due {
            let key = entry.key.clone();
            let deadline = runtime_deadline(self.entry_deadline_nanoseconds, self.clock.as_ref());
            let target = connection.clone();
            let outcome =
                with_runtime_deadline(deadline, self.clock.clone(), async move { target.restore(&entry).await }).await;
            let fields = |error: Option<LogValue>| {
                let mut fields = vec![
                    ("device", LogValue::public(self.device_id.clone())),
                    ("key", LogValue::private(key.as_str())),
                ];
                fields.extend(error.map(|error| ("error", error)));
                fields
            };
            match outcome {
                RuntimeDeadlineOutcome::Completed(Ok(())) => match self.ledger.remove(&key, &self.device_id) {
                    Ok(()) => report.restored.push(key.clone()),
                    Err(error) => {
                        // Undone on the device; the entry would be undone again, which is harmless.
                        LOG.debug("ledger_remove_failed", &fields(Some(LogValue::error(&error))));
                        let pending = Self::pending_diagnostic(&key, &self.device_id, "ledger_remove_failed");
                        report.pending.insert(key.clone(), pending);
                    }
                },
                RuntimeDeadlineOutcome::Completed(Err(error)) => {
                    LOG.debug("restore_failed", &fields(Some(LogValue::error(&error))));
                    let pending = Self::pending_diagnostic(&key, &self.device_id, error.code.as_str());
                    report.pending.insert(key.clone(), pending);
                }
                RuntimeDeadlineOutcome::TimedOut => {
                    LOG.debug("restore_timed_out", &fields(None));
                    let pending = Self::pending_diagnostic(&key, &self.device_id, "timeout");
                    report.pending.insert(key.clone(), pending);
                }
            }
        }

        let mut pending = crate::locked(&self.pending);
        for key in &report.restored {
            pending.remove(key);
        }
        pending.extend(report.pending.clone());
        report
    }

    /// Whether the end of `session_id` would undo a change that is still in effect: one of its
    /// `Session` entries. A ledger that cannot be read may hold one.
    pub fn undoes_at_the_end_of(&self, session_id: &str) -> bool {
        let end = DeviceRestoreMoment::SessionEnd { session_id: session_id.to_owned() };
        match self.ledger.entries(&self.device_id) {
            Ok(entries) => entries.iter().any(|entry| end.applies_to(entry, &self.process_owner)),
            Err(error) => {
                self.log_unreadable_ledger(&error);
                true
            }
        }
    }

    fn log_unreadable_ledger(&self, error: &TrailError) {
        LOG.debug(
            "ledger_read_failed",
            &[("device", LogValue::public(self.device_id.clone())), ("error", LogValue::error(error))],
        );
    }

    /// Writes before the change; keeps the first original of the key.
    pub fn record(
        &self,
        key: DeviceRestoreKey,
        original: Vec<u8>,
        lifetime: DeviceRestoreLifetime,
        session_id: &str,
    ) -> TrailResult<()> {
        self.ledger.record(
            DeviceRestoreEntry {
                key,
                original,
                lifetime,
                owner: self.process_owner.clone(),
                session_id: session_id.to_owned(),
                recorded_at: OffsetDateTime::now_utc(),
            },
            &self.device_id,
        )
    }

    pub fn forget(&self, key: &DeviceRestoreKey) -> TrailResult<()> {
        self.ledger.remove(key, &self.device_id)?;
        crate::locked(&self.pending).remove(key);
        Ok(())
    }

    /// The diagnostic never carries the saved value (a clipboard text, a proxy host).
    pub fn pending_diagnostic(key: &DeviceRestoreKey, device_id: &DeviceId, reason: &str) -> SafeDiagnostic {
        // A simulated location survives the channel that set it: name it, so a wrong GPS is not a
        // mystery.
        let (code, message) = if *key == DeviceRestoreKey::LOCATION_SIMULATION {
            (
                "ios_device_location_simulation_active",
                "A simulated location is still active on this device; Trail will clear it on the next attempt.",
            )
        } else {
            ("restore_pending", "Trail could not put back what it changed on this device; it will try again.")
        };
        SafeDiagnostic::new(
            code,
            message,
            vec![
                DiagnosticField::new("deviceId", device_id.as_str()),
                DiagnosticField::new("restoreKey", key.as_str()),
                DiagnosticField::new("reason", reason),
            ],
        )
    }
}
