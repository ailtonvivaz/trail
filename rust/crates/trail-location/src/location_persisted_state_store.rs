use crate::json_file::{self, iso8601};
use crate::location_models::LocationCoordinates;
use crate::location_place::LocationPlace;
use crate::location_places_models::LOG;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Mutex;
use time::OffsetDateTime;
use trail_base::{DeviceId, DeviceNamespace};
use trail_logging::LogValue;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationPersistedEntry {
    pub coordinates: LocationCoordinates,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub place: Option<LocationPlace>,
    #[serde(rename = "appliedAt", with = "iso8601")]
    pub applied_at: OffsetDateTime,
    /// The boot of the device the point was applied on: a restart or an erase gives another one,
    /// so the point is no longer what the device shows.
    #[serde(rename = "bootIdentity")]
    pub boot_identity: String,
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    #[serde(rename = "schemaVersion")]
    schema_version: i64,
    devices: BTreeMap<String, LocationPersistedEntry>,
}

const SCHEMA_VERSION: i64 = 2;

type Devices = BTreeMap<String, LocationPersistedEntry>;

/// The last location Trail applied to a device that cannot be read back (iOS Simulator, iPhone),
/// kept on disk so a daemon restart still knows what the device shows. One JSON file keyed by
/// device id, written atomically; a missing or unreadable file means "nothing persisted".
/// `LocationAppliedStateStore` clears an entry on `clear` and when the device restarts, is erased
/// or (iPhone) its Session ends, so a stale point is never reported.
pub struct LocationPersistedStateStore {
    file_path: PathBuf,
    entries: Mutex<Option<Devices>>,
}

impl LocationPersistedStateStore {
    pub fn new(file_path: impl Into<PathBuf>) -> Self {
        Self { file_path: file_path.into(), entries: Mutex::new(None) }
    }

    /// Only the namespaces whose provider cannot read the device location persist.
    pub fn persists(device_id: &DeviceId) -> bool {
        match device_id.namespace() {
            DeviceNamespace::IosSimulator | DeviceNamespace::IosDevice => true,
            DeviceNamespace::AndroidEmulator
            | DeviceNamespace::AndroidDevice
            | DeviceNamespace::IosInstance
            | DeviceNamespace::AndroidInstance
            | DeviceNamespace::IosAppiumDevice
            | DeviceNamespace::IosAppiumSimulator
            | DeviceNamespace::AndroidAppiumDevice
            | DeviceNamespace::AndroidAppiumEmulator => false,
        }
    }

    pub fn entry(&self, device_id: &DeviceId) -> Option<LocationPersistedEntry> {
        if !Self::persists(device_id) {
            return None;
        }
        self.with_devices(|devices| (devices.get(device_id.as_str()).cloned(), false))
    }

    pub fn save(&self, entry: LocationPersistedEntry, device_id: &DeviceId) {
        if !Self::persists(device_id) {
            return;
        }
        self.with_devices(|devices| {
            devices.insert(device_id.as_str().to_owned(), entry);
            ((), true)
        });
    }

    pub fn remove(&self, device_id: &DeviceId) {
        if !Self::persists(device_id) {
            return;
        }
        self.with_devices(|devices| ((), devices.remove(device_id.as_str()).is_some()));
    }

    /// Runs `body` on the loaded entries and writes them when it says they changed.
    fn with_devices<T>(&self, body: impl FnOnce(&mut Devices) -> (T, bool)) -> T {
        let mut loaded = self.entries.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let devices = loaded.get_or_insert_with(|| self.read_file());
        let (result, changed) = body(devices);
        if changed {
            self.write(devices);
        }
        result
    }

    fn read_file(&self) -> Devices {
        let data = match std::fs::read(&self.file_path) {
            Ok(data) => data,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Devices::new(),
            Err(error) => {
                LOG.debug("Persisted location state unreadable; ignoring it", &[("cause", LogValue::error(&error))]);
                return Devices::new();
            }
        };
        match serde_json::from_slice::<Envelope>(&data) {
            Ok(envelope) if envelope.schema_version == SCHEMA_VERSION => envelope.devices,
            Ok(_) => {
                LOG.debug("Persisted location state has another schema; ignoring it", &[]);
                Devices::new()
            }
            Err(error) => {
                LOG.debug("Persisted location state unreadable; ignoring it", &[("cause", LogValue::error(&error))]);
                Devices::new()
            }
        }
    }

    fn write(&self, devices: &Devices) {
        let envelope = Envelope { schema_version: SCHEMA_VERSION, devices: devices.clone() };
        let written = json_file::encode(&envelope)
            .map_err(std::io::Error::from)
            .and_then(|data| json_file::write_atomically(&self.file_path, &data));
        if let Err(error) = written {
            LOG.debug("Persisted location state not written", &[("cause", LogValue::error(&error))]);
        }
    }
}
