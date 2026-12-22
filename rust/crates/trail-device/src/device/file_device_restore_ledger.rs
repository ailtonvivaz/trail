//! The restore ledger on disk.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_host::{HostError, secure_fs};
use trail_logging::{Area, LogValue, Logger};

use crate::{DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLedger};

static LOG: Logger = Logger::new(Area::Runtime, "device-restore");

/// One JSON file per device under `directory`, named by a hash of the device ID, so what Trail
/// changed on a device survives a crashed or restarted daemon and is undone the next time a Session
/// opens on that device.
///
/// The entries can hold device data (the clipboard text before Trail wrote to it), so the file is
/// local to this host and readable only by the user: private file in a private directory, written
/// atomically. The content never goes to a log.
pub struct FileDeviceRestoreLedger {
    directory: PathBuf,
    lock: Mutex<()>,
}

fn storage_error(operation: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::Internal,
        "The device restore ledger could not be read or written.",
    )
    .detail("operation", operation)
}

fn host_error(operation: &str, error: &HostError) -> TrailError {
    LOG.debug(
        "ledger_storage_failed",
        &[
            ("operation", LogValue::private(operation)),
            ("error", LogValue::error(error)),
        ],
    );
    storage_error(operation)
}

fn io_error(operation: &str, error: &std::io::Error) -> TrailError {
    LOG.debug(
        "ledger_storage_failed",
        &[
            ("operation", LogValue::private(operation)),
            ("error", LogValue::error(error)),
        ],
    );
    storage_error(operation)
}

impl FileDeviceRestoreLedger {
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self {
            directory: directory.into(),
            lock: Mutex::new(()),
        }
    }

    /// A missing file is an empty ledger. Any other read error fails: treating it as empty would let
    /// the next `record` overwrite restorations that are still pending, so the callers fail instead
    /// (`record` and `remove` refuse to write; the restore coordinator logs and leaves the file alone
    /// for the next moment).
    ///
    /// A file that reads but does not decode can never be understood again, and refusing forever
    /// would stop Trail from recording any later change on this device. It is therefore moved aside
    /// to `<name>.corrupt-<milliseconds>` (never deleted, so the bytes stay for diagnosis or manual
    /// recovery) and the ledger starts empty. If the move itself fails, that fails too.
    fn read_entries(&self, device_id: &DeviceId) -> TrailResult<Vec<DeviceRestoreEntry>> {
        let path = self.file_path(device_id);
        let data = match std::fs::read(&path) {
            Ok(data) => data,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(error) => {
                LOG.debug(
                    "ledger_read_failed",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("error", LogValue::error(&error)),
                    ],
                );
                return Err(storage_error("read"));
            }
        };
        match serde_json::from_slice(&data) {
            Ok(entries) => Ok(entries),
            Err(error) => {
                let milliseconds = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_or(0, |elapsed| elapsed.as_millis());
                let mut quarantine = path.clone().into_os_string();
                quarantine.push(format!(".corrupt-{milliseconds}"));
                let quarantine = PathBuf::from(quarantine);
                LOG.debug(
                    "ledger_corrupt",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("quarantine", LogValue::private(file_name(&quarantine))),
                        ("error", LogValue::error(&error)),
                    ],
                );
                std::fs::rename(&path, &quarantine)
                    .map_err(|error| io_error("quarantine", &error))?;
                Ok(Vec::new())
            }
        }
    }

    fn write(&self, entries: &[DeviceRestoreEntry], device_id: &DeviceId) -> TrailResult<()> {
        secure_fs::create_private_directory(&self.directory)
            .map_err(|error| host_error("directory", &error))?;
        let data = serde_json::to_vec(entries).map_err(|error| {
            LOG.debug(
                "ledger_encode_failed",
                &[("error", LogValue::error(&error))],
            );
            storage_error("encode")
        })?;
        secure_fs::write_private_file(&self.file_path(device_id), &data)
            .map_err(|error| host_error("write", &error))
    }

    fn file_path(&self, device_id: &DeviceId) -> PathBuf {
        let digest: String = Sha256::digest(device_id.as_str().as_bytes())
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        self.directory.join(format!("{digest}.json"))
    }
}

fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default()
}

impl DeviceRestoreLedger for FileDeviceRestoreLedger {
    fn record(&self, entry: DeviceRestoreEntry, device_id: &DeviceId) -> TrailResult<()> {
        let _guard = crate::locked(&self.lock);
        let mut entries = self.read_entries(device_id)?;
        if entries.iter().any(|existing| existing.key == entry.key) {
            return Ok(());
        }
        entries.push(entry);
        self.write(&entries, device_id)
    }

    fn entries(&self, device_id: &DeviceId) -> TrailResult<Vec<DeviceRestoreEntry>> {
        let _guard = crate::locked(&self.lock);
        self.read_entries(device_id)
    }

    fn remove(&self, key: &DeviceRestoreKey, device_id: &DeviceId) -> TrailResult<()> {
        let _guard = crate::locked(&self.lock);
        let mut entries = self.read_entries(device_id)?;
        let before = entries.len();
        entries.retain(|entry| &entry.key != key);
        if entries.len() == before {
            return Ok(());
        }
        if entries.is_empty() {
            std::fs::remove_file(self.file_path(device_id))
                .map_err(|error| io_error("remove", &error))
        } else {
            self.write(&entries, device_id)
        }
    }
}
