//! Where Trail keeps its data.
//!
//! A release build shares one folder, so the app, its CLI and its MCP server meet the same
//! daemon. A development build gets a folder of its own keyed by the `traild` it runs, so builds
//! from different worktrees run side by side. `TRAIL_HOME` always wins. These rules and the key
//! derivation are the same as the Swift implementation, so both find the same folder.

use std::path::{Path, PathBuf};

pub const HOME_ENVIRONMENT_KEY: &str = "TRAIL_HOME";
const DATA_FOLDER_NAME: &str = "Trail";
const XDG_FOLDER_NAME: &str = "trail";

/// The product data roots inside one data folder.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailPaths {
    pub data_home: PathBuf,
}

impl TrailPaths {
    pub fn new(data_home: impl Into<PathBuf>) -> Self {
        Self { data_home: data_home.into() }
    }
    pub fn cache(&self) -> PathBuf { self.data_home.join("cache") }
    pub fn logs(&self) -> PathBuf { self.data_home.join("logs") }
    pub fn runtime(&self) -> PathBuf { self.data_home.join("runtime") }
    pub fn captures(&self) -> PathBuf { self.data_home.join("captures") }
    pub fn network_traffic(&self) -> PathBuf { self.data_home.join("network-traffic") }
    pub fn sessions(&self) -> PathBuf { self.data_home.join("sessions") }
    pub fn diagnostics(&self) -> PathBuf { self.data_home.join("diagnostics") }
    pub fn credentials(&self) -> PathBuf { self.runtime().join("credentials") }
    pub fn registry(&self) -> PathBuf { self.runtime().join("registry-v1.json") }
    pub fn startup_lock(&self) -> PathBuf { self.runtime().join("startup.lock") }
}

/// Resolves the data folder. `daemon_executable` is the `traild` this process runs or would
/// start; a development build keys its folder by it.
pub fn resolve_data_home(
    environment: &dyn Fn(&str) -> Option<String>,
    home_directory: &Path,
    daemon_executable: Option<&Path>,
    development: bool,
) -> PathBuf {
    if let Some(value) = environment(HOME_ENVIRONMENT_KEY).filter(|v| !v.is_empty()) {
        return PathBuf::from(value);
    }
    let base = release_home(environment, home_directory);
    match (development, daemon_executable) {
        (true, Some(executable)) => {
            let name = format!(
                "{}-dev",
                base.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
            );
            base.with_file_name(name).join(development_key(executable))
        }
        _ => base,
    }
}

/// The shared release folder for this host.
pub fn release_home(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        return home_directory.join("Library").join("Application Support").join(DATA_FOLDER_NAME);
    }
    if let Some(local) = environment("LOCALAPPDATA").filter(|v| !v.is_empty()) {
        return PathBuf::from(local).join(DATA_FOLDER_NAME);
    }
    if let Some(xdg) = environment("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join(XDG_FOLDER_NAME);
    }
    home_directory.join(".local").join("share").join(XDG_FOLDER_NAME)
}

/// A short, stable name for the folder of the build whose `traild` lives at `executable`:
/// FNV-1a 64 of the executable's directory, zero padded to 16 hex digits. Stable across runs and
/// hosts, unlike the standard hasher.
pub fn development_key(executable: &Path) -> String {
    let resolved = std::fs::canonicalize(executable).unwrap_or_else(|_| executable.to_path_buf());
    let directory = resolved.parent().map(Path::to_path_buf).unwrap_or_default();
    let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
    for byte in directory.to_string_lossy().as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01B3);
    }
    format!("{hash:016x}")
}

/// The current user's home directory.
pub fn user_home() -> Option<PathBuf> {
    #[cfg(windows)]
    let key = "USERPROFILE";
    #[cfg(not(windows))]
    let key = "HOME";
    std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trail_home_wins() {
        let env = |k: &str| (k == HOME_ENVIRONMENT_KEY).then(|| "/tmp/x".to_string());
        assert_eq!(resolve_data_home(&env, Path::new("/Users/dev"), None, true), PathBuf::from("/tmp/x"));
    }

    #[test]
    fn development_folder_is_keyed_by_the_daemon_directory() {
        let env = |_: &str| None;
        let home = resolve_data_home(&env, Path::new("/Users/dev"), Some(Path::new("/nonexistent/build/traild")), true);
        let key = development_key(Path::new("/nonexistent/build/traild"));
        assert_eq!(key.len(), 16);
        assert!(home.ends_with(key));
        if cfg!(target_os = "macos") {
            assert!(home.starts_with("/Users/dev/Library/Application Support/Trail-dev"));
        }
    }

    #[test]
    fn fnv_matches_the_reference_value() {
        // FNV-1a 64 of "/nonexistent/build", computed independently.
        let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
        for b in b"/nonexistent/build" {
            hash ^= u64::from(*b);
            hash = hash.wrapping_mul(0x100_0000_01B3);
        }
        assert_eq!(development_key(Path::new("/nonexistent/build/traild")), format!("{hash:016x}"));
    }
}
