use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::SystemTime;

use trail_base::EventStream;
use trail_ios_toolchain::{LOG, default_ios_simulator_device_set};
use trail_logging::LogValue;

use crate::folder_watch::ios_simulator_folder_changes;

/// "Language or region changed" on a Simulator (its Settings app), from the host file cfprefsd
/// rewrites for the global preferences (`AppleLanguages`, `AppleLocale`):
/// `data/Library/Preferences/.GlobalPreferences.plist`. cfprefsd replaces the file by rename, so a
/// watch on the file itself would go stale: the folder is watched and an event counts only when the
/// plist's modification date moved (other preference files share the folder). The time zone changes
/// only through Trail (`launchctl`), which the daemon signals itself.
pub struct IosSimulatorRegionalWatcher;

impl IosSimulatorRegionalWatcher {
    pub fn changes(udid: &str) -> EventStream<()> {
        Self::changes_in(&default_ios_simulator_device_set().join(udid))
    }

    pub(crate) fn changes_in(device: &Path) -> EventStream<()> {
        let preferences = device.join("data/Library/Preferences");
        let stamp = PreferencesStamp::new(preferences.join(".GlobalPreferences.plist"));
        ios_simulator_folder_changes(&preferences, device, move || stamp.moved())
    }
}

/// The plist's last seen modification date; `moved` is true once per change.
struct PreferencesStamp {
    file: PathBuf,
    seen: Mutex<Option<SystemTime>>,
}

impl PreferencesStamp {
    fn new(file: PathBuf) -> Self {
        let seen = Mutex::new(Self::modified(&file));
        Self { file, seen }
    }

    fn moved(&self) -> bool {
        let now = Self::modified(&self.file);
        let mut seen = self.seen.lock().unwrap_or_else(PoisonError::into_inner);
        if now == *seen {
            return false;
        }
        *seen = now;
        true
    }

    fn modified(file: &Path) -> Option<SystemTime> {
        match std::fs::symlink_metadata(file).and_then(|metadata| metadata.modified()) {
            Ok(modified) => Some(modified),
            Err(error) => {
                // Missing until the first preference is written: no date, the next write is a change.
                LOG.debug("Global preferences plist not readable", &[("error", LogValue::private(&error))]);
                None
            }
        }
    }
}
