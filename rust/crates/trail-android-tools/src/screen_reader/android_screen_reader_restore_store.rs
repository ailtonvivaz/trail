//! What Trail changed to turn TalkBack on, per device, kept until it turns TalkBack off again.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_android::{AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreRecord, AndroidTalkBackSettings};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

pub trait AndroidScreenReaderRestorePersisting: Send + Sync {
    fn load(&self, device_id: &DeviceId) -> TrailResult<Option<AndroidTalkBackSettings>>;
    fn save(&self, settings: &AndroidTalkBackSettings, device_id: &DeviceId) -> TrailResult<()>;
    fn remove(&self, device_id: &DeviceId) -> TrailResult<()>;
}

/// The adapter's restore files: a record saved here belongs to this daemon process, so the next
/// acquisition by another one restores it and this one's shutdown does.
pub struct AndroidScreenReaderRestoreFiles {
    pub files: AndroidTalkBackRestoreFiles,
}

fn file_failure(error: std::io::Error) -> TrailError {
    trail_android::log::SCREEN_READER
        .debug("TalkBack restore record could not be kept", &[("error", LogValue::error(&error))]);
    TrailError::new(
        TrailErrorCode::Internal,
        "The device's own screen reader settings could not be kept on this computer.",
    )
}

impl AndroidScreenReaderRestorePersisting for AndroidScreenReaderRestoreFiles {
    fn load(&self, device_id: &DeviceId) -> TrailResult<Option<AndroidTalkBackSettings>> {
        Ok(self.files.load(device_id).map_err(file_failure)?.map(|record| record.settings))
    }

    fn save(&self, settings: &AndroidTalkBackSettings, device_id: &DeviceId) -> TrailResult<()> {
        self.files.save(&AndroidTalkBackRestoreRecord::new(settings.clone()), device_id).map_err(file_failure)
    }

    fn remove(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.files.remove(device_id).map_err(file_failure)
    }
}

/// With `persistence`, a daemon that dies with TalkBack on restores it on the next acquisition.
#[derive(Default)]
pub struct AndroidScreenReaderRestoreStore {
    originals: Mutex<HashMap<DeviceId, AndroidTalkBackSettings>>,
    persistence: Option<Arc<dyn AndroidScreenReaderRestorePersisting>>,
}

impl AndroidScreenReaderRestoreStore {
    pub fn new(persistence: Option<Arc<dyn AndroidScreenReaderRestorePersisting>>) -> Self {
        Self { originals: Mutex::default(), persistence }
    }

    /// The store over the adapter's restore files in `data_directory`.
    pub fn in_data_directory(data_directory: &std::path::Path) -> Self {
        Self::new(Some(Arc::new(AndroidScreenReaderRestoreFiles {
            files: AndroidTalkBackRestoreFiles::new(data_directory),
        })))
    }

    fn originals(&self) -> MutexGuard<'_, HashMap<DeviceId, AndroidTalkBackSettings>> {
        self.originals.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn preserve_if_absent(&self, settings: &AndroidTalkBackSettings, device_id: &DeviceId) -> TrailResult<()> {
        let mut originals = self.originals();
        if originals.contains_key(device_id) {
            return Ok(());
        }
        // A record an earlier daemon left (its restore failed) is still the state before Trail, now
        // this daemon's to put back.
        let persisted = match &self.persistence {
            Some(persistence) => persistence.load(device_id)?,
            None => None,
        };
        let original = persisted.unwrap_or_else(|| settings.clone());
        originals.insert(device_id.clone(), original.clone());
        match &self.persistence {
            Some(persistence) => persistence.save(&original, device_id),
            None => Ok(()),
        }
    }

    pub fn take(&self, device_id: &DeviceId) -> TrailResult<Option<AndroidTalkBackSettings>> {
        let mut original = self.originals().remove(device_id);
        if let Some(persistence) = &self.persistence {
            if original.is_none() {
                original = persistence.load(device_id)?;
            }
            persistence.remove(device_id)?;
        }
        Ok(original)
    }
}
