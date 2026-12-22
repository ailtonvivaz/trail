//! What Trail changed to turn TalkBack on for one device, kept on disk until Trail turns it off
//! again.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use trail_base::DeviceId;

use crate::log::{SCREEN_READER as LOG, error_field, private};
use crate::talkback::{AndroidScreenReaderConnection, AndroidTalkBackSettings};

/// This daemon process. The adapter and the Tool provider share it.
pub fn process_owner() -> &'static str {
    static OWNER: OnceLock<String> = OnceLock::new();
    OWNER.get_or_init(|| uuid::Uuid::new_v4().to_string())
}

/// `owner` is the daemon process that turned TalkBack on: a record of another process is a daemon
/// that died with TalkBack on, restored on the next acquisition.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidTalkBackRestoreRecord {
    pub settings: AndroidTalkBackSettings,
    pub owner: String,
}

impl AndroidTalkBackRestoreRecord {
    pub fn new(settings: AndroidTalkBackSettings) -> Self {
        Self { settings, owner: process_owner().to_owned() }
    }
}

/// One JSON file per device under `<data home>/screen-reader/`.
#[derive(Debug, Clone)]
pub struct AndroidTalkBackRestoreFiles {
    pub directory: PathBuf,
}

impl AndroidTalkBackRestoreFiles {
    pub fn new(data_directory: &Path) -> Self {
        Self { directory: data_directory.join("screen-reader") }
    }

    pub fn load(&self, device_id: &DeviceId) -> io::Result<Option<AndroidTalkBackRestoreRecord>> {
        match fs::read(self.file(device_id)) {
            Ok(data) => Ok(Some(serde_json::from_slice(&data)?)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub fn save(&self, record: &AndroidTalkBackRestoreRecord, device_id: &DeviceId) -> io::Result<()> {
        fs::create_dir_all(&self.directory)?;
        let file = self.file(device_id);
        let staged = file.with_extension("json.tmp");
        fs::write(&staged, serde_json::to_vec(record)?)?;
        fs::rename(&staged, &file)
    }

    pub fn remove(&self, device_id: &DeviceId) -> io::Result<()> {
        match fs::remove_file(self.file(device_id)) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }

    fn file(&self, device_id: &DeviceId) -> PathBuf {
        let safe: String = device_id
            .as_str()
            .chars()
            .map(|c| if c.is_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
            .collect();
        self.directory.join(format!("talkback-{safe}.json"))
    }
}

/// When a Session's connection puts TalkBack back.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidTalkBackRestoreMoment {
    /// A new Session: only a record a dead daemon left.
    Acquisition,
    /// The daemon stops: only this process's record.
    RuntimeShutdown,
}

impl AndroidTalkBackRestoreMoment {
    pub fn applies_to(self, record: &AndroidTalkBackRestoreRecord) -> bool {
        match self {
            Self::Acquisition => record.owner != process_owner(),
            Self::RuntimeShutdown => record.owner == process_owner(),
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Acquisition => "acquisition",
            Self::RuntimeShutdown => "runtimeShutdown",
        }
    }
}

/// Writes back the settings a record kept and drops the record, when `moment` covers it. Best
/// effort: a failure is logged and the record stays for the next chance. Returns whether it
/// restored.
pub async fn restore_talkback(
    connection: &dyn AndroidScreenReaderConnection,
    moment: AndroidTalkBackRestoreMoment,
    device_id: &DeviceId,
    files: &AndroidTalkBackRestoreFiles,
) -> bool {
    let failed = |error: &dyn std::fmt::Display| {
        LOG.debug(
            "TalkBack restore failed",
            &[
                ("device", trail_logging::LogValue::id(device_id)),
                ("moment", private(moment.name())),
                error_field(&error),
            ],
        );
        false
    };
    let record = match files.load(device_id) {
        Ok(Some(record)) if moment.applies_to(&record) => record,
        Ok(_) => return false,
        Err(error) => return failed(&error),
    };
    if let Err(error) = connection.apply_talkback_settings(&record.settings).await {
        return failed(&error);
    }
    if let Err(error) = files.remove(device_id) {
        return failed(&error);
    }
    LOG.debug(
        "TalkBack restored",
        &[("device", trail_logging::LogValue::id(device_id)), ("moment", private(moment.name()))],
    );
    true
}
