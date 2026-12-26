//! Files every Trail on this computer shares, whatever its data folder. They sit beside the release
//! data folder; each has an environment override for tests.

use std::path::{Path, PathBuf};

use trail_host::paths::release_home;

use super::TrailProduct;

fn beside_release(environment: &dyn Fn(&str) -> Option<String>, home: &Path, suffix: &str) -> PathBuf {
    let release = release_home(environment, home);
    let name = release.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    release.with_file_name(format!("{name}{suffix}"))
}

fn override_of(environment: &dyn Fn(&str) -> Option<String>, key: &str) -> Option<PathBuf> {
    environment(key).filter(|value| !value.is_empty()).map(PathBuf::from)
}

/// Where every Trail records which devices it drives. `TRAIL_DEVICE_OWNERS_DIR` overrides it.
pub fn device_owners_directory(environment: &dyn Fn(&str) -> Option<String>, home: &Path) -> PathBuf {
    override_of(environment, "TRAIL_DEVICE_OWNERS_DIR").unwrap_or_else(|| beside_release(environment, home, "-devices"))
}

/// The list of iPhones every Trail shares. `None` with `TRAIL_HOME` set: an isolated test daemon
/// neither reads nor writes the shared list.
pub fn shared_ios_device_list_file(environment: &dyn Fn(&str) -> Option<String>, home: &Path) -> Option<PathBuf> {
    if override_of(environment, TrailProduct::HOME_ENVIRONMENT_KEY).is_some() {
        return None;
    }
    Some(beside_release(environment, home, "-shared").join("ios-devices.json"))
}

/// Where every Trail records who started the adb server on port 5037. `TRAIL_ADB_SERVER_RECORD`
/// overrides it.
pub fn adb_server_record_file(environment: &dyn Fn(&str) -> Option<String>, home: &Path) -> PathBuf {
    override_of(environment, "TRAIL_ADB_SERVER_RECORD")
        .unwrap_or_else(|| beside_release(environment, home, "-adb-server.json"))
}
