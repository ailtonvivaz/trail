//! The settings of network sharing and the devices added to it.

use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_host::DaemonSecureFile;

const MAXIMUM_SETTINGS_BYTES: usize = 1_024 * 1_024;

/// A physical device added to network sharing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NetworkSharingDeviceKind {
    Iphone,
    Ipad,
    Android,
    Other,
}

impl NetworkSharingDeviceKind {
    pub const ALL: [Self; 4] = [Self::Iphone, Self::Ipad, Self::Android, Self::Other];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Iphone => "iphone",
            Self::Ipad => "ipad",
            Self::Android => "android",
            Self::Other => "other",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }

    /// iPadOS browsers call themselves a Mac.
    pub fn from_user_agent(user_agent: &str) -> Self {
        if user_agent.contains("iPhone") {
            Self::Iphone
        } else if user_agent.contains("iPad") || user_agent.contains("Macintosh") {
            Self::Ipad
        } else if user_agent.contains("Android") {
            Self::Android
        } else {
            Self::Other
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkSharingDevice {
    pub id: String,
    /// The secret part of its address. Only its own setup page shows it.
    pub code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub kind: NetworkSharingDeviceKind,
    /// When it last read a QR code.
    #[serde(with = "reference_date")]
    pub added_at: SystemTime,
    /// This Mac's name or address, and port, in its Wi-Fi settings.
    pub host: String,
    pub port: u16,
    /// Where it last fetched its automatic proxy file from: the proxy takes connections from there
    /// only. Before its first fetch (`last_used_at` is `None`), where it was added from.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ip_address: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "optional_reference_date")]
    pub last_used_at: Option<SystemTime>,
}

/// `settings.json` of network sharing, readable only by its owner (it holds the devices' secrets).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NetworkSharingSettings {
    pub enabled: bool,
    /// Zero stands for a number no port can have; the reader replaces it with its own.
    #[serde(deserialize_with = "port")]
    pub port: u16,
    pub domains: Vec<String>,
    pub devices: Vec<NetworkSharingDevice>,
}

impl NetworkSharingSettings {
    pub fn new(port: u16) -> Self {
        Self { enabled: false, port, domains: Vec::new(), devices: Vec::new() }
    }
}

fn port<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u16, D::Error> {
    Ok(u16::try_from(i64::deserialize(deserializer)?).unwrap_or(0))
}

/// Dates are stored as seconds since 2001-01-01 UTC.
mod reference_date {
    use super::*;

    const REFERENCE_UNIX_SECONDS: u64 = 978_307_200;

    fn reference() -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(REFERENCE_UNIX_SECONDS)
    }

    pub fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        let seconds = match date.duration_since(reference()) {
            Ok(after) => after.as_secs_f64(),
            Err(before) => -before.duration().as_secs_f64(),
        };
        serializer.serialize_f64(seconds)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let seconds = f64::deserialize(deserializer)?;
        let span = Duration::try_from_secs_f64(seconds.abs()).map_err(serde::de::Error::custom)?;
        let date = if seconds < 0.0 { reference().checked_sub(span) } else { reference().checked_add(span) };
        date.ok_or_else(|| serde::de::Error::custom("date out of range"))
    }
}

mod optional_reference_date {
    use super::*;

    pub fn serialize<S: Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => reference_date::serialize(date, serializer),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
        #[derive(Deserialize)]
        struct Date(#[serde(with = "reference_date")] SystemTime);
        Ok(Option::<Date>::deserialize(deserializer)?.map(|date| date.0))
    }
}

#[derive(Debug, Clone)]
pub struct NetworkSharingStore {
    directory: PathBuf,
}

impl NetworkSharingStore {
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self { directory: directory.into() }
    }

    pub fn load(&self) -> TrailResult<Option<NetworkSharingSettings>> {
        DaemonSecureFile::prepare_directory(&self.directory).map_err(|error| failure(&error))?;
        let file = self.file();
        if !file.exists() {
            return Ok(None);
        }
        let data = DaemonSecureFile::read_user_only(&file, MAXIMUM_SETTINGS_BYTES).map_err(|error| failure(&error))?;
        serde_json::from_slice(&data).map(Some).map_err(|error| failure(&error))
    }

    pub fn save(&self, settings: &NetworkSharingSettings) -> TrailResult<()> {
        DaemonSecureFile::prepare_directory(&self.directory).map_err(|error| failure(&error))?;
        let data = serde_json::to_vec(settings).map_err(|error| failure(&error))?;
        DaemonSecureFile::write_atomically(&data, &self.file()).map_err(|error| failure(&error))
    }

    fn file(&self) -> PathBuf {
        self.directory.join("settings.json")
    }
}

fn failure(error: &dyn std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, format!("The network sharing settings could not be used: {error}"))
}
