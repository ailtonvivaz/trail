//! `<data home>/devices/preferences.json`, one document per installation.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_logging::{Area, LogValue, Logger};

use crate::atomic_file;
use crate::foundation_json::{self, Layout, Slashes};
use crate::physical_device_preferences_controller::{PhysicalDevicePreferences, PhysicalDevicePreferencesStoring};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "physical-device-preferences");

/// A missing file is the defaults; a file Trail cannot read is reported and treated as the
/// defaults (off), never a failed startup.
pub struct FilePhysicalDevicePreferencesStore {
    file: PathBuf,
    /// One read or write at a time.
    access: tokio::sync::Mutex<()>,
}

impl FilePhysicalDevicePreferencesStore {
    pub fn new(data_directory: &Path) -> Self {
        Self { file: data_directory.join("devices").join("preferences.json"), access: tokio::sync::Mutex::new(()) }
    }

    pub fn file(&self) -> &Path {
        &self.file
    }
}

#[async_trait]
impl PhysicalDevicePreferencesStoring for FilePhysicalDevicePreferencesStore {
    async fn load(&self) -> PhysicalDevicePreferences {
        let _access = self.access.lock().await;
        if !self.file.exists() {
            return PhysicalDevicePreferences::default();
        }
        let preferences = std::fs::read(&self.file)
            .map_err(|error| error.to_string())
            .and_then(|data| serde_json::from_slice(&data).map_err(|error| error.to_string()));
        preferences.unwrap_or_else(|reason| {
            LOG.notice(
                "Physical device preferences could not be read; using the defaults",
                &[("path", LogValue::private(self.file.display())), ("reason", LogValue::private(reason))],
            );
            PhysicalDevicePreferences::default()
        })
    }

    async fn save(&self, preferences: PhysicalDevicePreferences) -> TrailResult<()> {
        let _access = self.access.lock().await;
        let failed = |cause: String| could_not_save("physical device preferences", &self.file, &cause);
        let data = foundation_json::encode(&preferences, Layout::Pretty, Slashes::Escaped)
            .map_err(|error| failed(error.to_string()))?;
        atomic_file::write_creating_folder(&self.file, &data).map_err(|error| failed(error.to_string()))
    }
}
