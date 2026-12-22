//! Counts host process spawns per signature, as a measuring instrument.

use std::collections::HashMap;
use std::future::Future;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use trail_base::{ContinuousRuntimeClock, OnDrop, RuntimeClock, SharedClock};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Runtime, "spawn");

/// What a host process spawn is, without the parts that differ on every call.
///
/// `adb -s emulator-5554 shell dumpsys fingerprint` and the same command for another serial are
/// one row in the ledger: the executable's base name plus the first words that name the work,
/// with device identifiers, paths, numbers and option flags dropped.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SpawnSignature {
    /// The executable's last path component (`adb`, `xcrun`).
    pub executable: String,
    /// Up to `MAXIMUM_WORDS` words that say what the command does (`simctl spawn launchctl list`).
    pub subcommand: String,
}

/// Verbs whose following arguments carry user data and never belong in a ledger row.
const PAYLOAD_VERBS: [&str; 17] = [
    "text",
    "put",
    "write",
    "set",
    "setprop",
    "echo",
    "start",
    "startservice",
    "broadcast",
    "openurl",
    "launch",
    "push",
    "pbcopy",
    "addmedia",
    "keyevent",
    "set-password",
    "set-pin",
];
const MORE_PAYLOAD_VERBS: [&str; 3] = ["set-pattern", "verify", "clear"];

const OPTIONS_WITH_VALUE: [&str; 14] = [
    "-s", "--udid", "--device", "-P", "-H", "-p", "--set", "-avd", "-grpc", "-port", "-v", "-b",
    "-t", "-n",
];
const MORE_OPTIONS_WITH_VALUE: [&str; 2] = ["--user", "--pid"];

impl SpawnSignature {
    pub const MAXIMUM_WORDS: usize = 4;

    pub fn new(executable: impl Into<String>, subcommand: impl Into<String>) -> Self {
        Self {
            executable: executable.into(),
            subcommand: subcommand.into(),
        }
    }

    pub fn make(executable: &str, arguments: &[impl AsRef<str>]) -> Self {
        let name = Path::new(executable)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or(executable);
        let mut words: Vec<&str> = Vec::new();
        let mut skip_next = false;
        let mut saw_payload_verb = false;
        for argument in arguments {
            let argument = argument.as_ref();
            if words.len() >= Self::MAXIMUM_WORDS || saw_payload_verb {
                break;
            }
            if skip_next {
                skip_next = false;
                continue;
            }
            if argument.starts_with('-') {
                // An option that takes the device (`adb -s <serial>`, `--udid <udid>`) carries its
                // value in the next argument.
                if OPTIONS_WITH_VALUE.contains(&argument)
                    || MORE_OPTIONS_WITH_VALUE.contains(&argument)
                {
                    skip_next = true;
                }
                continue;
            }
            // A whole shell line in one argument (`adb shell "dumpsys activity; ps -A"`): its
            // first words are the work.
            for token in argument
                .split([' ', ';', '|'])
                .filter(|word| !word.is_empty())
            {
                if words.len() >= Self::MAXIMUM_WORDS {
                    break;
                }
                if Self::is_variable(token) {
                    continue;
                }
                words.push(token);
                // What follows these verbs is the caller's data (typed text, a setting's value,
                // an intent's extras): the signature ends at the verb.
                if PAYLOAD_VERBS.contains(&token) || MORE_PAYLOAD_VERBS.contains(&token) {
                    saw_payload_verb = true;
                    break;
                }
            }
        }
        Self::new(name, words.join(" "))
    }

    /// A device identifier, a path, a number or a `key=value`: true of this one call only.
    fn is_variable(token: &str) -> bool {
        token.is_empty()
            || token.starts_with(['-', '/', '~'])
            || token.contains(['=', ':'])
            || token.starts_with("emulator-")
            || token.chars().all(|c| c.is_numeric() || c == '.')
            || Self::is_uuid(token)
    }

    fn is_uuid(token: &str) -> bool {
        let groups: Vec<&str> = token.split('-').collect();
        groups
            .iter()
            .map(|g| g.chars().count())
            .eq([8, 4, 4, 4, 12])
            && groups
                .iter()
                .all(|group| group.chars().all(|c| c.is_ascii_hexdigit()))
    }
}

/// How a spawn ended, as far as the ledger cares.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SpawnOutcome {
    /// The process ran to the end and the caller got its result.
    Finished,
    /// The caller failed: timeout, cancellation, or the process could not be started.
    Failed,
    /// A process that stays up (a log follower, the emulator): counted when it starts, never timed.
    Started,
}

/// One row of a ledger window. Fields are declared in the order the file writes them.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpawnLedgerEntry {
    pub count: u64,
    pub failures: u64,
    /// Spawns counted at start only (`SpawnOutcome::Started`); they add nothing to the durations.
    pub long_running: u64,
    pub maximum_nanoseconds: u64,
    pub signature: SpawnSignature,
    pub total_nanoseconds: u64,
}

impl SpawnLedgerEntry {
    pub fn new(signature: SpawnSignature) -> Self {
        Self {
            count: 0,
            failures: 0,
            long_running: 0,
            maximum_nanoseconds: 0,
            signature,
            total_nanoseconds: 0,
        }
    }

    /// Mean of the timed spawns, or `None` when every spawn in the window was long-running.
    pub fn mean_nanoseconds(&self) -> Option<u64> {
        let timed = self.count.saturating_sub(self.long_running);
        self.total_nanoseconds.checked_div(timed)
    }
}

/// Counts host process spawns per signature.
///
/// Off unless `TRAIL_SPAWN_LEDGER=1`: a disabled ledger costs one load of a constant per spawn and
/// records nothing. It is a measuring instrument, never product behaviour: nothing reads it to
/// decide what to do.
#[derive(Debug)]
pub struct SpawnLedger {
    pub is_enabled: bool,
    entries: Mutex<HashMap<SpawnSignature, SpawnLedgerEntry>>,
}

impl SpawnLedger {
    pub fn new(is_enabled: bool) -> Self {
        Self {
            is_enabled,
            entries: Mutex::default(),
        }
    }

    /// The process-wide ledger every executor reports to.
    pub fn shared() -> &'static Arc<SpawnLedger> {
        static SHARED: OnceLock<Arc<SpawnLedger>> = OnceLock::new();
        SHARED.get_or_init(|| {
            Arc::new(Self::new(
                std::env::var("TRAIL_SPAWN_LEDGER").is_ok_and(|value| value == "1"),
            ))
        })
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<SpawnSignature, SpawnLedgerEntry>> {
        // Each update is complete before the lock is released.
        self.entries.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn record(
        &self,
        executable: &str,
        arguments: &[impl AsRef<str>],
        duration_nanoseconds: u64,
        outcome: SpawnOutcome,
    ) {
        if !self.is_enabled {
            return;
        }
        let signature = SpawnSignature::make(executable, arguments);
        let mut entries = self.lock();
        let entry = entries
            .entry(signature.clone())
            .or_insert_with(|| SpawnLedgerEntry::new(signature));
        entry.count += 1;
        match outcome {
            SpawnOutcome::Finished => {}
            SpawnOutcome::Failed => entry.failures += 1,
            SpawnOutcome::Started => entry.long_running += 1,
        }
        if outcome != SpawnOutcome::Started {
            entry.total_nanoseconds = entry.total_nanoseconds.saturating_add(duration_nanoseconds);
            entry.maximum_nanoseconds = entry.maximum_nanoseconds.max(duration_nanoseconds);
        }
    }

    /// Runs `body` as one spawn and records how long it took and whether it failed. Dropping the
    /// future before it ends counts as a failure.
    pub async fn measure<T, E>(
        &self,
        executable: &str,
        arguments: &[impl AsRef<str> + Sync],
        body: impl Future<Output = Result<T, E>>,
    ) -> Result<T, E> {
        if !self.is_enabled {
            return body.await;
        }
        let clock = ContinuousRuntimeClock;
        let start = clock.now();
        let record = |outcome| {
            self.record(
                executable,
                arguments,
                clock.now().saturating_sub(start),
                outcome,
            );
        };
        let cancelled = OnDrop::new(|| record(SpawnOutcome::Failed));
        let result = body.await;
        cancelled.disarm();
        record(if result.is_ok() {
            SpawnOutcome::Finished
        } else {
            SpawnOutcome::Failed
        });
        result
    }

    /// Counts a process that stays up. Its lifetime is not a cost per call, so it is not timed.
    pub fn record_start(&self, executable: &str, arguments: &[impl AsRef<str>]) {
        self.record(executable, arguments, 0, SpawnOutcome::Started);
    }

    /// The current window, busiest signature first, without resetting it.
    pub fn snapshot(&self) -> Vec<SpawnLedgerEntry> {
        Self::sorted(self.lock().values().cloned().collect())
    }

    /// The current window, busiest signature first; the next window starts empty.
    pub fn drain(&self) -> Vec<SpawnLedgerEntry> {
        let window = self.lock().drain().map(|(_, entry)| entry).collect();
        Self::sorted(window)
    }

    fn sorted(mut entries: Vec<SpawnLedgerEntry>) -> Vec<SpawnLedgerEntry> {
        entries.sort_by(|left, right| {
            right
                .count
                .cmp(&left.count)
                .then_with(|| left.signature.executable.cmp(&right.signature.executable))
                .then_with(|| left.signature.subcommand.cmp(&right.signature.subcommand))
        });
        entries
    }
}

/// ISO 8601 in UTC, to the second.
mod iso8601_seconds {
    use super::*;
    use serde::{Deserializer, Serializer};

    pub fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        let seconds = OffsetDateTime::from(*date).unix_timestamp();
        let text = OffsetDateTime::from_unix_timestamp(seconds)
            .map_err(serde::ser::Error::custom)?
            .format(&Rfc3339)
            .map_err(serde::ser::Error::custom)?;
        serializer.serialize_str(&text)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        OffsetDateTime::parse(&text, &Rfc3339)
            .map(SystemTime::from)
            .map_err(serde::de::Error::custom)
    }
}

/// An integral number of seconds is written without a fraction.
fn seconds_number<S: serde::Serializer>(value: &f64, serializer: S) -> Result<S::Ok, S::Error> {
    if value.fract() == 0.0 && value.abs() < 9.0e15 {
        serializer.serialize_i64(*value as i64)
    } else {
        serializer.serialize_f64(*value)
    }
}

/// One ledger window as written to disk: one JSON object per line.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpawnLedgerWindow {
    #[serde(with = "iso8601_seconds")]
    pub ended_at: SystemTime,
    pub entries: Vec<SpawnLedgerEntry>,
    pub total_spawns: u64,
    #[serde(serialize_with = "seconds_number")]
    pub window_seconds: f64,
}

impl SpawnLedgerWindow {
    pub fn new(ended_at: SystemTime, window_seconds: f64, entries: Vec<SpawnLedgerEntry>) -> Self {
        Self {
            ended_at,
            total_spawns: entries.iter().map(|entry| entry.count).sum(),
            entries,
            window_seconds,
        }
    }

    /// `"<count> <executable> <subcommand>"` for the busiest signatures, for one log line.
    pub fn summary(&self, limit: usize) -> String {
        self.entries
            .iter()
            .take(limit)
            .map(|entry| {
                format!(
                    "{} {} {}",
                    entry.count, entry.signature.executable, entry.signature.subcommand
                )
            })
            .collect::<Vec<_>>()
            .join(", ")
    }
}

/// Closes a ledger window on an interval: one debug log line and one NDJSON line per window.
pub struct SpawnLedgerReporter {
    ledger: Arc<SpawnLedger>,
    file: PathBuf,
    window_seconds: f64,
    clock: SharedClock,
}

impl SpawnLedgerReporter {
    pub const DEFAULT_WINDOW_SECONDS: f64 = 60.0;
    pub const FILE_NAME: &'static str = "spawn-ledger.ndjson";
    const SUMMARY_LIMIT: usize = 8;

    pub fn new(ledger: Arc<SpawnLedger>, directory: &Path, window_seconds: f64) -> Self {
        Self {
            ledger,
            file: directory.join(Self::FILE_NAME),
            window_seconds,
            clock: ContinuousRuntimeClock::shared(),
        }
    }

    pub fn with_clock(mut self, clock: SharedClock) -> Self {
        self.clock = clock;
        self
    }

    /// Reports until the future is dropped, which closes the window that was open so its spawns
    /// are not lost. Returns at once when the ledger is off.
    pub async fn run(&self) {
        if !self.ledger.is_enabled {
            return;
        }
        LOG.notice(
            "Spawn ledger on",
            &[("file", LogValue::private(self.file.display()))],
        );
        let _last_window = OnDrop::new(|| self.flush(SystemTime::now()));
        let window = Duration::try_from_secs_f64(self.window_seconds).unwrap_or(Duration::MAX);
        loop {
            self.clock.sleep_for(window).await;
            self.flush(SystemTime::now());
        }
    }

    /// Closes the current window now. An empty window is still written: "no spawns" is a result.
    pub fn flush(&self, now: SystemTime) {
        let window = SpawnLedgerWindow::new(now, self.window_seconds, self.ledger.drain());
        LOG.debug(
            "Spawn window",
            &[
                ("spawns", LogValue::public(window.total_spawns)),
                ("seconds", LogValue::public(self.window_seconds as i64)),
                (
                    "busiest",
                    LogValue::private(window.summary(Self::SUMMARY_LIMIT)),
                ),
            ],
        );
        if let Err(error) = Self::append(&window, &self.file) {
            LOG.debug(
                "Spawn ledger write failed",
                &[("error", LogValue::private(error))],
            );
        }
    }

    fn append(
        window: &SpawnLedgerWindow,
        file: &Path,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        let mut line = serde_json::to_vec(window)?;
        line.push(b'\n');
        if !file.try_exists()? {
            if let Some(directory) = file.parent() {
                std::fs::create_dir_all(directory)?;
            }
            // Owner-only: the ledger names what the daemon ran on this machine.
            trail_host::secure_fs::write_private_file(file, &line)?;
            return Ok(());
        }
        let mut handle = std::fs::OpenOptions::new().append(true).open(file)?;
        handle.write_all(&line)?;
        Ok(())
    }
}
