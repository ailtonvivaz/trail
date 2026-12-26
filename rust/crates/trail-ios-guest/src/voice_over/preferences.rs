//! The device's accessibility preferences, read on the host from the Simulator's data directory.

use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VoiceOverPreference {
    /// `VoiceOverTouchEnabled`; `None` when the file cannot be read (no file yet is off).
    pub enabled: Option<bool>,
    /// When the file last changed.
    pub modified: Option<SystemTime>,
}

#[derive(Debug, Clone)]
pub struct IosSimulatorAccessibilityPreferences {
    pub file: PathBuf,
}

impl IosSimulatorAccessibilityPreferences {
    pub fn new(udid: &str) -> Self {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        Self::in_directory(udid, &home.join("Library/Developer/CoreSimulator/Devices"))
    }

    pub fn in_directory(udid: &str, devices_directory: &Path) -> Self {
        Self { file: devices_directory.join(udid).join("data/Library/Preferences/com.apple.Accessibility.plist") }
    }

    pub fn voice_over_enabled(&self) -> VoiceOverPreference {
        let read = || -> io::Result<VoiceOverPreference> {
            let modified = std::fs::metadata(&self.file)?.modified()?;
            let data = std::fs::read(&self.file)?;
            let value = plist::from_bytes::<plist::Value>(&data).map_err(io::Error::other)?;
            let enabled =
                value.as_dictionary().and_then(|root| root.get("VoiceOverTouchEnabled")).is_some_and(|value| {
                    value.as_boolean().unwrap_or_else(|| value.as_signed_integer().is_some_and(|number| number != 0))
                });
            Ok(VoiceOverPreference { enabled: Some(enabled), modified: Some(modified) })
        };
        match read() {
            Ok(preference) => preference,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                VoiceOverPreference { enabled: Some(false), modified: None }
            }
            Err(error) => {
                LOG.debug(
                    "Accessibility preferences unreadable",
                    &[("path", LogValue::private(self.file.display())), ("cause", LogValue::error(&error))],
                );
                VoiceOverPreference { enabled: None, modified: None }
            }
        }
    }
}
