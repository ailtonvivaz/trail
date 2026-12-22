//! The iPhones every Trail of this user has seen (`trail_host::paths::shared_ios_device_list_file`).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceNamespace, TrailResult};
use trail_device::{KnownDevice, KnownDeviceStore};
use trail_host::DaemonSecureFile;
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};

static LOG: Logger = Logger::new(Area::Daemon, "shared-ios-devices");

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedIosDevice {
    pub udid: String,
    pub last_seen_milliseconds: i64,
}

#[derive(Serialize, Deserialize)]
struct Document {
    devices: Vec<SharedIosDevice>,
}

/// UDIDs and when each was last seen, nothing secret: the pair record is still read from usbmuxd.
///
/// Over Wi-Fi an advert carries no UDID, so discovery can only match it against candidate UDIDs. A
/// fresh data folder knows none, but another Trail of the same user does.
///
/// One per process, each write atomic. A read-modify-write across two daemons can lose an entry
/// written in the same instant; the next sighting writes it again. A file Trail cannot read is
/// reported at debug and treated as empty. Without a file (an isolated `TRAIL_HOME` daemon) it
/// reads and writes nothing.
pub struct SharedIosDeviceList {
    file: Option<PathBuf>,
    /// One read-modify-write at a time.
    access: tokio::sync::Mutex<()>,
}

impl SharedIosDeviceList {
    /// An iPhone no Trail of this user saw for this long leaves the list (sold, unpaired): the list
    /// does not only grow.
    pub const MAXIMUM_AGE_MILLISECONDS: i64 = 180 * 24 * 60 * 60 * 1000;

    pub fn new(file: Option<PathBuf>) -> Self {
        Self { file, access: tokio::sync::Mutex::new(()) }
    }

    pub fn file(&self) -> Option<&Path> {
        self.file.as_deref()
    }

    pub async fn entries(&self) -> Vec<SharedIosDevice> {
        let _access = self.access.lock().await;
        self.file.as_deref().map(read).unwrap_or_default()
    }

    pub async fn udids(&self) -> Vec<String> {
        self.entries().await.into_iter().map(|device| device.udid).collect()
    }

    /// Adds the sightings, keeping the newest `last_seen_milliseconds` per UDID, and drops entries
    /// older than the maximum age; writes only when the file changes.
    pub async fn record(&self, sightings: Vec<SharedIosDevice>) {
        let Some(file) = self.file.as_deref().filter(|_| !sightings.is_empty()) else { return };
        let _access = self.access.lock().await;
        let mut seen: BTreeMap<String, i64> = BTreeMap::new();
        for device in read(file) {
            let newest = seen.entry(device.udid).or_insert(device.last_seen_milliseconds);
            *newest = (*newest).max(device.last_seen_milliseconds);
        }
        let before = seen.clone();
        for sighting in sightings.into_iter().filter(|sighting| !sighting.udid.is_empty()) {
            let newest = seen.entry(sighting.udid).or_insert(sighting.last_seen_milliseconds);
            *newest = (*newest).max(sighting.last_seen_milliseconds);
        }
        let newest = seen.values().copied().max().unwrap_or_default();
        seen.retain(|_, last_seen| newest.saturating_sub(*last_seen) <= Self::MAXIMUM_AGE_MILLISECONDS);
        if seen == before {
            return;
        }
        let devices = seen
            .into_iter()
            .map(|(udid, last_seen_milliseconds)| SharedIosDevice { udid, last_seen_milliseconds })
            .collect();
        let written = foundation_json::encode(&Document { devices }, Layout::Pretty, Slashes::Escaped)
            .map_err(|error| error.to_string())
            .and_then(|data| DaemonSecureFile::write_atomically(&data, file).map_err(|error| error.to_string()));
        if let Err(reason) = written {
            log_failure("Shared iPhone list could not be written", file, reason);
        }
    }
}

fn read(file: &Path) -> Vec<SharedIosDevice> {
    if !file.exists() {
        return Vec::new();
    }
    let document = std::fs::read(file)
        .map_err(|error| error.to_string())
        .and_then(|data| serde_json::from_slice::<Document>(&data).map_err(|error| error.to_string()));
    match document {
        Ok(document) => document.devices,
        Err(reason) => {
            log_failure("Shared iPhone list could not be read; treating it as empty", file, reason);
            Vec::new()
        }
    }
}

fn log_failure(message: &'static str, file: &Path, reason: String) {
    LOG.debug(message, &[("path", LogValue::private(file.display())), ("reason", LogValue::private(reason))]);
}

/// The folder's known-device store, plus a copy of each iPhone's UDID into the shared list: what
/// this Trail remembers (read at start, written whenever the known set changes) becomes a candidate
/// for every other Trail's discovery.
pub struct SharedListRecordingKnownDeviceStore {
    base: Arc<dyn KnownDeviceStore>,
    shared: Arc<SharedIosDeviceList>,
}

impl SharedListRecordingKnownDeviceStore {
    pub fn new(base: Arc<dyn KnownDeviceStore>, shared: Arc<SharedIosDeviceList>) -> Self {
        Self { base, shared }
    }
}

#[async_trait]
impl KnownDeviceStore for SharedListRecordingKnownDeviceStore {
    async fn load(&self) -> Vec<KnownDevice> {
        let devices = self.base.load().await;
        self.shared.record(sightings(&devices)).await;
        devices
    }

    async fn save(&self, devices: Vec<KnownDevice>) -> TrailResult<()> {
        let sightings = sightings(&devices);
        self.base.save(devices).await?;
        self.shared.record(sightings).await;
        Ok(())
    }
}

fn sightings(devices: &[KnownDevice]) -> Vec<SharedIosDevice> {
    devices
        .iter()
        .filter(|device| device.device_id.namespace() == DeviceNamespace::IosDevice)
        .map(|device| SharedIosDevice {
            udid: device.device_id.native_identifier().to_owned(),
            last_seen_milliseconds: device.last_seen_milliseconds,
        })
        .collect()
}
