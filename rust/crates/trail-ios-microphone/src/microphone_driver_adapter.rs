//! Serves the daemon's driver operations from the Core Audio driver.

use std::collections::HashSet;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_daemon_application::{DaemonMicrophoneDriverControlling, DaemonMicrophoneDriverStatus};
use trail_ios_stream::IosSimulatorSound;

use crate::{TrailMicrophoneDriver, TrailMicrophoneDriverStatus};

pub struct MicrophoneDriverAdapter {
    driver: Arc<TrailMicrophoneDriver>,
}

impl MicrophoneDriverAdapter {
    pub fn new(driver: Arc<TrailMicrophoneDriver>) -> Self {
        Self { driver }
    }

    fn map(status: TrailMicrophoneDriverStatus) -> DaemonMicrophoneDriverStatus {
        match status {
            TrailMicrophoneDriverStatus::Installed => DaemonMicrophoneDriverStatus::Installed,
            TrailMicrophoneDriverStatus::Missing => DaemonMicrophoneDriverStatus::Missing,
            TrailMicrophoneDriverStatus::Outdated => DaemonMicrophoneDriverStatus::Outdated,
            TrailMicrophoneDriverStatus::NotLoaded => DaemonMicrophoneDriverStatus::NotLoaded,
        }
    }
}

#[async_trait]
impl DaemonMicrophoneDriverControlling for MicrophoneDriverAdapter {
    async fn status(&self) -> DaemonMicrophoneDriverStatus {
        Self::map(self.driver.status())
    }

    async fn install(&self) -> TrailResult<DaemonMicrophoneDriverStatus> {
        self.driver.install().await.map(Self::map)
    }

    async fn remove(&self) -> TrailResult<DaemonMicrophoneDriverStatus> {
        self.driver.remove().await.map(Self::map)
    }

    fn simulators_without_sound(&self, udids: &HashSet<String>) -> HashSet<String> {
        IosSimulatorSound::simulators_without_sound(udids)
    }
}
