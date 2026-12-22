//! Who started the adb server, and the record Trail keeps of the ones it started.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Android, "device");

/// A wall-clock instant as the record file holds it: seconds since 2001-01-01 00:00:00 UTC. Every
/// Trail daemon on the computer reads the same file, so the encoding is part of it.
#[derive(Debug, Clone, Copy, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(transparent)]
pub struct AndroidProcessStartTime(pub f64);

impl AndroidProcessStartTime {
    const REFERENCE_UNIX_SECONDS: f64 = 978_307_200.0;
    pub const DISTANT_PAST: Self = Self(-63_114_076_800.0);
    pub const DISTANT_FUTURE: Self = Self(63_113_904_000.0);

    pub fn from_unix_seconds(seconds: f64) -> Self {
        Self(seconds - Self::REFERENCE_UNIX_SECONDS)
    }

    pub fn now() -> Self {
        let seconds = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |elapsed| elapsed.as_secs_f64());
        Self::from_unix_seconds(seconds)
    }
}

/// A process as the system knows it: a PID alone is reused, PID plus start time is not.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AndroidProcessIdentity {
    pub pid: i32,
    pub started_at: AndroidProcessStartTime,
}

/// What Trail wrote when one of its daemons started the adb server (`start-server`): which server
/// process listened on 5037 afterwards and which daemon started it. macOS grants Local Network to
/// the app responsible for the process that started the server, so the starter decides whether
/// Trail may restart it.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AndroidADBServerRecord {
    #[serde(rename = "serverPID")]
    pub server_pid: i32,
    pub starter: AndroidProcessIdentity,
}

/// Who started the adb server that listens now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndroidADBServerStarter {
    /// This daemon.
    ThisTrail,
    /// A Trail daemon that has quit (the app relaunched or updated): Trail restarts it by itself.
    TrailGone,
    /// Another Trail daemon that still runs: left alone.
    OtherTrail,
    /// No Trail record matches: Android Studio, a terminal, React Native, Flutter. Only with
    /// consent.
    OtherProgram,
}

impl AndroidADBServerStarter {
    pub const ALL: [Self; 4] = [Self::ThisTrail, Self::TrailGone, Self::OtherTrail, Self::OtherProgram];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ThisTrail => "this_trail",
            Self::TrailGone => "trail_gone",
            Self::OtherTrail => "other_trail",
            Self::OtherProgram => "other_program",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|starter| starter.as_str() == raw)
    }

    /// `is_alive` says whether exactly that process (PID and start time) still runs.
    pub fn classify(
        record: Option<&AndroidADBServerRecord>,
        listening_pid: Option<i32>,
        me: AndroidProcessIdentity,
        is_alive: impl FnOnce(&AndroidProcessIdentity) -> bool,
    ) -> Self {
        let Some(record) = record.filter(|record| Some(record.server_pid) == listening_pid) else {
            return Self::OtherProgram;
        };
        if record.starter == me {
            Self::ThisTrail
        } else if is_alive(&record.starter) {
            Self::OtherTrail
        } else {
            Self::TrailGone
        }
    }
}

/// The record file, shared by every Trail daemon on this computer (the adb server is one per
/// computer).
#[derive(Debug, Clone)]
pub struct AndroidADBServerRecordStore {
    pub file: PathBuf,
}

impl AndroidADBServerRecordStore {
    pub fn new(file: impl Into<PathBuf>) -> Self {
        Self { file: file.into() }
    }

    /// `None` when there is no record or it cannot be read (a missing record is the common case).
    pub fn read(&self) -> Option<AndroidADBServerRecord> {
        if !self.file.exists() {
            return None;
        }
        let read = std::fs::read(&self.file)
            .and_then(|data| serde_json::from_slice(&data).map_err(std::io::Error::from));
        match read {
            Ok(record) => Some(record),
            Err(error) => {
                LOG.debug("adb server record unreadable", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    /// Replaces the file in one step, so a daemon reading it never sees half a record.
    pub fn write(&self, record: &AndroidADBServerRecord) -> std::io::Result<()> {
        let parent = self.file.parent().unwrap_or(Path::new("."));
        std::fs::create_dir_all(parent)?;
        let staged = self.file.with_extension(format!("json.{}.tmp", std::process::id()));
        std::fs::write(&staged, serde_json::to_vec(record)?)?;
        std::fs::rename(&staged, &self.file)
    }
}
