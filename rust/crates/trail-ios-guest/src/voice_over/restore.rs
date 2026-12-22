//! What says Trail turned VoiceOver on, kept on disk until Trail turns it off again.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use trail_base::DeviceId;
use trail_runtime::screen_reader_restore_owner;

/// Trail turned VoiceOver on for this device; `owner` is the daemon process that did it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosVoiceOverRestoreRecord {
    pub owner: String,
}

impl Default for IosVoiceOverRestoreRecord {
    fn default() -> Self {
        Self { owner: screen_reader_restore_owner().to_owned() }
    }
}

/// One JSON file per device under `<data home>/screen-reader/`, next to Android's TalkBack records.
#[derive(Debug, Clone)]
pub struct IosVoiceOverRestoreFiles {
    pub directory: PathBuf,
}

impl IosVoiceOverRestoreFiles {
    pub fn new(data_directory: &Path) -> Self {
        Self { directory: data_directory.join("screen-reader") }
    }

    pub fn load(&self, device_id: &DeviceId) -> io::Result<Option<IosVoiceOverRestoreRecord>> {
        match fs::read(self.file(device_id)) {
            Ok(data) => Ok(Some(serde_json::from_slice(&data)?)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub fn save(&self, record: &IosVoiceOverRestoreRecord, device_id: &DeviceId) -> io::Result<()> {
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
        self.directory.join(format!("voiceover-{}.json", crate::record_name::sanitized(device_id.as_str())))
    }
}

/// When a Session puts VoiceOver back off.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosVoiceOverRestoreMoment {
    /// A new Session: only a record a dead daemon left.
    Acquisition,
    /// The daemon stops: only this process's record.
    RuntimeShutdown,
}

impl IosVoiceOverRestoreMoment {
    pub fn applies(self, record: &IosVoiceOverRestoreRecord) -> bool {
        let own = record.owner == screen_reader_restore_owner();
        match self {
            Self::Acquisition => !own,
            Self::RuntimeShutdown => own,
        }
    }
}
