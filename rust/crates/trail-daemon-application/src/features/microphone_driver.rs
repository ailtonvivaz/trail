//! Trail Microphone, the virtual input simulators use for file and speech sources: what the daemon
//! asks of the host that installs it.

use std::collections::HashSet;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonMicrophoneDriverStatus {
    Installed,
    Missing,
    Outdated,
    NotLoaded,
}

impl DaemonMicrophoneDriverStatus {
    pub const ALL: [Self; 4] = [Self::Installed, Self::Missing, Self::Outdated, Self::NotLoaded];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Installed => "installed",
            Self::Missing => "missing",
            Self::Outdated => "outdated",
            Self::NotLoaded => "not_loaded",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|status| status.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonMicrophoneDriverAction {
    Install,
    Remove,
}

/// An open iOS Simulator, as the driver's state names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonMicrophoneDriverSimulator {
    pub device_id: DeviceId,
    pub name: String,
}

/// Trail Microphone and the open simulators its install or removal affects.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonMicrophoneDriverReport {
    pub status: DaemonMicrophoneDriverStatus,
    /// Open iOS simulators: changing the driver restarts Core Audio and leaves each without sound.
    pub open_simulators: Vec<DaemonMicrophoneDriverSimulator>,
    /// Open iOS simulators booted before Core Audio last restarted: no sound until they restart.
    pub simulators_without_sound: Vec<DaemonMicrophoneDriverSimulator>,
}

/// The host's Trail Microphone driver. Reading the status never prompts; install and remove show
/// the system's administrator prompt.
#[async_trait]
pub trait DaemonMicrophoneDriverControlling: Send + Sync {
    async fn status(&self) -> DaemonMicrophoneDriverStatus;
    async fn install(&self) -> TrailResult<DaemonMicrophoneDriverStatus>;
    async fn remove(&self) -> TrailResult<DaemonMicrophoneDriverStatus>;
    /// The booted simulators, by UDID, that started before Core Audio last restarted.
    fn simulators_without_sound(&self, udids: &HashSet<String>) -> HashSet<String>;
}
