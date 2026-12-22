use std::fs;
use std::io;
use std::marker::PhantomData;
use std::path::{Path, PathBuf};

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use trail_base::DeviceId;

/// The time zone Trail set on a Simulator, kept across its reboots.
///
/// `launchctl setenv TZ` lives in the running `launchd_sim` and ends with it, while the language
/// and region live in the device's own preferences and survive. The record lets the next Session
/// on that device put the time zone back.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosSimulatorTimeZoneRecord {
    /// IANA identifier the device should run in.
    pub time_zone: String,
    /// The boot the time zone is known to be in place for; `None` right after Trail set it, before
    /// a Session open confirmed it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub boot_identity: Option<String>,
}

/// One JSON file per device under `<data>/regional/ios/`, named `<prefix>-<udid>.json`.
#[derive(Debug)]
pub struct IosSimulatorRegionalRecordFiles<R> {
    pub directory: PathBuf,
    prefix: &'static str,
    record: PhantomData<fn() -> R>,
}

impl<R> Clone for IosSimulatorRegionalRecordFiles<R> {
    fn clone(&self) -> Self {
        Self { directory: self.directory.clone(), prefix: self.prefix, record: PhantomData }
    }
}

pub type IosSimulatorTimeZoneFiles = IosSimulatorRegionalRecordFiles<IosSimulatorTimeZoneRecord>;

impl IosSimulatorTimeZoneFiles {
    pub fn new(data_directory: &Path) -> Self {
        Self::with_prefix(data_directory, "time-zone")
    }
}

impl<R: Serialize + DeserializeOwned> IosSimulatorRegionalRecordFiles<R> {
    pub fn with_prefix(data_directory: &Path, prefix: &'static str) -> Self {
        Self { directory: data_directory.join("regional").join("ios"), prefix, record: PhantomData }
    }

    pub fn load(&self, device_id: &DeviceId) -> io::Result<Option<R>> {
        match fs::read(self.file(device_id)) {
            Ok(data) => Ok(Some(serde_json::from_slice(&data)?)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub fn save(&self, record: &R, device_id: &DeviceId) -> io::Result<()> {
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
        let safe = crate::record_name::sanitized(device_id.native_identifier());
        self.directory.join(format!("{}-{safe}.json", self.prefix))
    }
}
