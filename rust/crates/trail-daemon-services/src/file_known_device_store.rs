//! The known physical devices on disk: `<data home>/devices/known-devices.json`, one document per
//! installation.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::TrailResult;
use trail_device::{KnownDevice, KnownDeviceStore};
use trail_host::DaemonSecureFile;
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "known-devices");

#[derive(Serialize, Deserialize)]
struct Document {
    devices: Vec<KnownDevice>,
}

/// Each write is atomic, keys sorted so the file diffs cleanly. A file Trail cannot read is
/// reported and treated as empty: the list then refills from the next discovery and the file is
/// written again, never a failed startup.
pub struct FileKnownDeviceStore {
    file: PathBuf,
    /// One read or write at a time.
    access: tokio::sync::Mutex<()>,
}

impl FileKnownDeviceStore {
    pub fn new(data_directory: &Path) -> Self {
        Self { file: data_directory.join("devices").join("known-devices.json"), access: tokio::sync::Mutex::new(()) }
    }

    pub fn file(&self) -> &Path {
        &self.file
    }
}

#[async_trait]
impl KnownDeviceStore for FileKnownDeviceStore {
    async fn load(&self) -> Vec<KnownDevice> {
        let _access = self.access.lock().await;
        if !self.file.exists() {
            return Vec::new();
        }
        let document = std::fs::read(&self.file)
            .map_err(|error| error.to_string())
            .and_then(|data| serde_json::from_slice::<Document>(&data).map_err(|error| error.to_string()));
        match document {
            Ok(document) => document.devices,
            Err(reason) => {
                LOG.notice(
                    "Known devices could not be read; starting with none",
                    &[("path", LogValue::private(self.file.display())), ("reason", LogValue::private(reason))],
                );
                Vec::new()
            }
        }
    }

    async fn save(&self, devices: Vec<KnownDevice>) -> TrailResult<()> {
        let _access = self.access.lock().await;
        let failed = |cause: String| could_not_save("known devices", &self.file, &cause);
        let data = foundation_json::encode(&Document { devices }, Layout::Pretty, Slashes::Escaped)
            .map_err(|error| failed(error.to_string()))?;
        // Device serials and names are personal data: a 0600 file in a 0700 directory, like the
        // other daemon state.
        DaemonSecureFile::write_atomically(&data, &self.file).map_err(|error| failed(error.to_string()))
    }
}
