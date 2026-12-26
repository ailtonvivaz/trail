use std::path::PathBuf;
use std::time::Duration;

use trail_host::paths::TrailPaths;

/// Where the simulator modules keep their files and how long they wait.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorConfiguration {
    pub data_directory: PathBuf,
    pub xcrun_path: String,
    /// Bounds one `simctl` listing. Right after a Simulator boots, CoreSimulator answers a
    /// `simctl list` in 10 s or more for a while, so the bound leaves room for that.
    pub discovery_timeout: Duration,
    pub boot_timeout: Duration,
    pub stop_timeout: Duration,
    /// Safety net of the stop wait, which wakes on device-set changes; not the poll beat.
    pub stop_poll_interval: Duration,
    /// How long a booted guest may lack its display before the adapter restarts it.
    pub display_grace: Duration,
    pub display_poll_interval: Duration,
}

impl IosSimulatorConfiguration {
    pub fn new(data_directory: impl Into<PathBuf>) -> Self {
        Self {
            data_directory: data_directory.into(),
            xcrun_path: "/usr/bin/xcrun".to_owned(),
            discovery_timeout: Duration::from_secs(30),
            boot_timeout: Duration::from_secs(120),
            stop_timeout: Duration::from_secs(30),
            stop_poll_interval: Duration::from_secs(1),
            display_grace: Duration::from_secs(3),
            display_poll_interval: Duration::from_millis(250),
        }
    }

    pub fn session_directory(&self) -> PathBuf {
        TrailPaths::new(&self.data_directory).sessions()
    }
}
