//! Where Trail keeps its data.
//!
//! A release build shares one folder, so the app, its CLI and its MCP server meet the same
//! daemon. A development build gets a folder of its own keyed by the `traild` it runs, so builds
//! from different worktrees run side by side. `TRAIL_HOME` always wins. These rules and the key
//! derivation are the same as the Swift implementation, so both find the same folder.

use std::path::{Component, Path, PathBuf};

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Install, "data-home");

pub const HOME_ENVIRONMENT_KEY: &str = "TRAIL_HOME";
/// Where every Trail of this user records which device it holds, instead of the default beside the
/// release folder.
pub const DEVICE_OWNERS_ENVIRONMENT_KEY: &str = "TRAIL_DEVICE_OWNERS_DIR";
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
    pub fn cache(&self) -> PathBuf {
        self.data_home.join("cache")
    }
    pub fn logs(&self) -> PathBuf {
        self.data_home.join("logs")
    }
    pub fn runtime(&self) -> PathBuf {
        self.data_home.join("runtime")
    }
    pub fn captures(&self) -> PathBuf {
        self.data_home.join("captures")
    }
    pub fn network_traffic(&self) -> PathBuf {
        self.data_home.join("network-traffic")
    }
    pub fn certificate_authority(&self) -> PathBuf {
        self.data_home.join("ca")
    }
    pub fn sessions(&self) -> PathBuf {
        self.data_home.join("sessions")
    }
    pub fn diagnostics(&self) -> PathBuf {
        self.data_home.join("diagnostics")
    }
    pub fn credentials(&self) -> PathBuf {
        self.runtime().join("credentials")
    }
    pub fn registry(&self) -> PathBuf {
        self.runtime().join("registry-v1.json")
    }
    pub fn startup_lock(&self) -> PathBuf {
        self.runtime().join("startup.lock")
    }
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
        let home = standardized(Path::new(&value));
        LOG.debug(
            "Data folder resolved",
            &[("source", LogValue::public(HOME_ENVIRONMENT_KEY)), ("home", LogValue::private(home.display()))],
        );
        return home;
    }
    let base = release_home(environment, home_directory);
    match (development, daemon_executable) {
        (true, Some(executable)) => {
            let name =
                format!("{}-dev", base.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
            let home = standardized(&base.with_file_name(name).join(development_key(executable)));
            LOG.debug(
                "Data folder resolved",
                &[
                    ("source", LogValue::public("development")),
                    ("home", LogValue::private(home.display())),
                    ("traild", LogValue::private(executable.display())),
                ],
            );
            home
        }
        _ => {
            LOG.debug(
                "Data folder resolved",
                &[("source", LogValue::public("release")), ("home", LogValue::private(base.display()))],
            );
            base
        }
    }
}

/// The folder every Trail of this user shares to record which device each one holds: one per
/// user, whatever data folder each Trail uses. `TRAIL_DEVICE_OWNERS_DIR` replaces it (tests).
pub fn device_owners_directory(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> PathBuf {
    if let Some(value) = environment(DEVICE_OWNERS_ENVIRONMENT_KEY).filter(|v| !v.is_empty()) {
        return standardized(Path::new(&value));
    }
    let release = release_home(environment, home_directory);
    let name = format!("{}-devices", release.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    standardized(&release.with_file_name(name))
}

/// The list of iPhones every Trail of this user shares, beside the release folder: an iPhone one
/// Trail has seen is a candidate for all of them. `None` for a process with `TRAIL_HOME` set, an
/// isolated daemon that neither reads nor writes it.
pub fn shared_ios_device_list_file(
    environment: &dyn Fn(&str) -> Option<String>,
    home_directory: &Path,
) -> Option<PathBuf> {
    if environment(HOME_ENVIRONMENT_KEY).is_some_and(|value| !value.is_empty()) {
        return None;
    }
    let release = release_home(environment, home_directory);
    let folder = release.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    Some(standardized(&release.with_file_name(format!("{folder}-shared")).join("ios-devices.json")))
}

/// The one record of the adb server a Trail of this user started, shared by all of them beside the
/// release folder. `TRAIL_ADB_SERVER_RECORD` replaces it (tests).
pub fn adb_server_record_file(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> PathBuf {
    if let Some(value) = environment("TRAIL_ADB_SERVER_RECORD").filter(|v| !v.is_empty()) {
        return standardized(Path::new(&value));
    }
    let release = release_home(environment, home_directory);
    let folder = release.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    standardized(&release.with_file_name(format!("{folder}-adb-server.json")))
}

/// `path` made absolute against the current folder, with `.` and `..` resolved by name (links are
/// not followed).
pub fn standardized(path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir().map(|current| current.join(path)).unwrap_or_else(|_| path.to_path_buf())
    };
    let mut result = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other.as_os_str()),
        }
    }
    result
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
    let resolved = resolving_symlinks(executable);
    let directory = resolved.parent().map(Path::to_path_buf).unwrap_or_default();
    let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
    for byte in directory.to_string_lossy().as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01B3);
    }
    format!("{hash:016x}")
}

/// [`std::fs::canonicalize`], in the form every program takes. Windows answers with a verbatim path
/// (`\\?\C:\…`), which many programs do not open: it loses that prefix when the plain path is short
/// enough to name the same file.
pub fn canonicalize(path: impl AsRef<Path>) -> std::io::Result<PathBuf> {
    let resolved = std::fs::canonicalize(path)?;
    #[cfg(windows)]
    {
        /// The longest path Windows takes without the prefix, its NUL included.
        const MAX_PATH: usize = 260;
        let plain = resolved.to_str().and_then(|text| text.strip_prefix(r"\\?\"));
        // `\\?\UNC\…` names a network folder and has no drive letter.
        if let Some(plain) = plain.filter(|text| text.as_bytes().get(1) == Some(&b':') && text.len() < MAX_PATH) {
            return Ok(PathBuf::from(plain));
        }
    }
    Ok(resolved)
}

/// `path` with its links resolved and made absolute. On macOS a resolved path under `/private`
/// drops that prefix when the shorter path names the same existing file (`/tmp`, `/var`).
pub fn resolving_symlinks(path: &Path) -> PathBuf {
    let resolved = canonicalize(path).unwrap_or_else(|_| standardized(path));
    if cfg!(target_os = "macos")
        && let Ok(rest) = resolved.strip_prefix("/private")
    {
        let shorter = Path::new("/").join(rest);
        if shorter.exists() {
            return shorter;
        }
    }
    resolved
}

/// The executable this process runs, with its links resolved.
pub fn current_executable() -> Option<PathBuf> {
    std::env::current_exe().ok().map(|executable| resolving_symlinks(&executable))
}

/// Where an installed Trail keeps its resources: `Contents/Resources` of the app bundle whose
/// `Contents/MacOS` holds `executable`, otherwise the executable's own folder.
pub fn resources_directory(executable: Option<&Path>) -> Option<PathBuf> {
    let executable = executable?;
    let directory = resolving_symlinks(executable).parent().map(Path::to_path_buf).unwrap_or_default();
    let contents = directory.parent().map(Path::to_path_buf).unwrap_or_default();
    let bundle_extension =
        contents.parent().and_then(Path::extension).map(|extension| extension.to_string_lossy().to_lowercase());
    let in_bundle = directory.file_name().is_some_and(|name| name == "MacOS")
        && contents.file_name().is_some_and(|name| name == "Contents")
        && bundle_extension.as_deref() == Some("app");
    if !in_bundle {
        return Some(directory);
    }
    Some(contents.join("Resources"))
}

/// The current user's home directory.
pub fn user_home() -> Option<PathBuf> {
    #[cfg(windows)]
    let key = "USERPROFILE";
    #[cfg(not(windows))]
    let key = "HOME";
    std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from)
}

/// The root of the volume the system runs from. On Windows it names the drive: a bare `/` there is
/// the drive this process happens to be in.
pub fn system_volume() -> PathBuf {
    #[cfg(windows)]
    {
        let drive = std::env::var("SystemDrive").ok().filter(|drive| !drive.is_empty());
        PathBuf::from(format!("{}\\", drive.as_deref().unwrap_or("C:")))
    }
    #[cfg(not(windows))]
    PathBuf::from("/")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_system_volume_is_an_absolute_root_whatever_the_current_folder() {
        let volume = system_volume();
        assert!(volume.is_absolute(), "{}", volume.display());
        assert_eq!(volume.parent(), None);
        assert!(volume.exists());
    }

    /// `path` as this host makes it absolute: a Windows path starts at a drive.
    fn absolute(path: &str) -> PathBuf {
        std::path::absolute(path).unwrap()
    }

    #[test]
    fn the_owners_folder_sits_beside_the_release_folder_unless_overridden() {
        let env = |_: &str| None;
        let owners = device_owners_directory(&env, Path::new("/Users/dev"));
        if cfg!(target_os = "macos") {
            assert_eq!(owners, PathBuf::from("/Users/dev/Library/Application Support/Trail-devices"));
        }
        let env = |k: &str| (k == DEVICE_OWNERS_ENVIRONMENT_KEY).then(|| "/tmp/owners/../shared".to_string());
        assert_eq!(device_owners_directory(&env, Path::new("/Users/dev")), absolute("/tmp/shared"));
    }

    #[test]
    fn the_shared_iphone_list_sits_beside_the_release_folder_and_an_isolated_daemon_has_none() {
        let shared = shared_ios_device_list_file(&|_| None, Path::new("/Users/dev"));
        if cfg!(target_os = "macos") {
            let expected = "/Users/dev/Library/Application Support/Trail-shared/ios-devices.json";
            assert_eq!(shared, Some(PathBuf::from(expected)));
        }
        let env = |k: &str| (k == HOME_ENVIRONMENT_KEY).then(|| "/tmp/trail-x".to_string());
        assert_eq!(shared_ios_device_list_file(&env, Path::new("/Users/dev")), None);
    }

    #[test]
    fn trail_home_wins() {
        let env = |k: &str| (k == HOME_ENVIRONMENT_KEY).then(|| "/tmp/x".to_string());
        assert_eq!(resolve_data_home(&env, Path::new("/Users/dev"), None, true), absolute("/tmp/x"));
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
        // FNV-1a 64 of the folder's path, computed independently.
        let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
        for b in absolute("/nonexistent/build").to_string_lossy().bytes() {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(0x100_0000_01B3);
        }
        assert_eq!(development_key(Path::new("/nonexistent/build/traild")), format!("{hash:016x}"));
    }
}
