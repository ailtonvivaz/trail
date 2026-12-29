//! What Trail asked servers to open and has not proved closed, on disk so a daemon that died
//! leaves nothing running.

use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailResult};

use crate::locked;
use crate::registry::{read_json, write_json};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct LedgerRecord {
    pub(crate) attempt: String,
    pub(crate) device_id: DeviceId,
    pub(crate) server: String,
    pub(crate) idle_limit_seconds: u64,
    /// `None` while the server has not answered the request to open.
    pub(crate) session_id: Option<String>,
}

#[derive(Default, Serialize, Deserialize)]
struct Stored {
    #[serde(default)]
    sessions: Vec<LedgerRecord>,
}

pub(crate) struct SessionLedger {
    directory: PathBuf,
    writing: Mutex<()>,
}

impl SessionLedger {
    pub(crate) fn new(directory: PathBuf) -> Self {
        Self { directory, writing: Mutex::new(()) }
    }

    pub(crate) fn records(&self) -> TrailResult<Vec<LedgerRecord>> {
        Ok(read_json::<Stored>(&self.file())?.sessions)
    }

    pub(crate) fn add(&self, record: LedgerRecord) -> TrailResult<()> {
        self.change(|sessions| sessions.push(record))
    }

    pub(crate) fn opened(&self, attempt: &str, session_id: &str) -> TrailResult<()> {
        self.change(|sessions| {
            if let Some(record) = sessions.iter_mut().find(|record| record.attempt == attempt) {
                record.session_id = Some(session_id.to_owned());
            }
        })
    }

    pub(crate) fn remove(&self, attempt: &str) -> TrailResult<()> {
        self.change(|sessions| sessions.retain(|record| record.attempt != attempt))
    }

    fn file(&self) -> PathBuf {
        self.directory.join("sessions-v1.json")
    }

    fn change(&self, change: impl FnOnce(&mut Vec<LedgerRecord>)) -> TrailResult<()> {
        let _writing = locked(&self.writing);
        let mut stored: Stored = read_json(&self.file())?;
        change(&mut stored.sessions);
        write_json(&self.directory, &self.file(), &stored)
    }
}
