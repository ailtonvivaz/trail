//! Which provider this daemon starts and where it keeps its data.

use std::path::{Path, PathBuf};

use trail_host::paths::TrailPaths;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosProviderConfiguration {
    pub executable: PathBuf,
    /// The provider's own data folder.
    pub data_directory: PathBuf,
    /// The one Capture gallery, which the provider shares.
    pub captures: PathBuf,
    /// Where the daemon keeps the settings that hold for iOS devices too.
    pub settings: PathBuf,
}

impl IosProviderConfiguration {
    /// Names the provider to start; empty turns iOS off.
    pub const EXECUTABLE_KEY: &'static str = "TRAIL_IOS_PROVIDER";
    pub const EXECUTABLE_NAME: &'static str = "traild-ios";

    /// The provider `environment` names, else the one beside the daemon; `None` when there is none
    /// or the host is not a Mac.
    pub fn resolve(
        data_directory: &Path,
        environment: &dyn Fn(&str) -> Option<String>,
        daemon_executable: Option<&Path>,
    ) -> Option<Self> {
        if !cfg!(target_os = "macos") {
            return None;
        }
        let executable = match environment(Self::EXECUTABLE_KEY) {
            Some(named) if named.is_empty() => return None,
            Some(named) => PathBuf::from(named),
            None => {
                let daemon = daemon_executable?;
                let resolved = daemon.canonicalize().unwrap_or_else(|_| daemon.to_path_buf());
                resolved.parent().map(|folder| folder.join(Self::EXECUTABLE_NAME)).filter(|path| path.is_file())?
            }
        };
        Some(Self::new(executable, data_directory))
    }

    pub fn new(executable: PathBuf, data_directory: &Path) -> Self {
        Self {
            executable,
            data_directory: data_directory.join("ios-provider"),
            captures: TrailPaths::new(data_directory).captures(),
            settings: data_directory.to_path_buf(),
        }
    }
}
