//! Platform setup: what each platform lacks, and the daemon-owned jobs that set it up.

mod platform_setup_job_store;
mod platform_setup_service;
mod platform_setup_support;

pub use platform_setup_job_store::PlatformSetupJobStore;
pub use platform_setup_service::{
    PlatformSetupService, PlatformSetupServiceConfiguration, PlatformSetupStart, PlatformSetupTarget,
};
pub use platform_setup_support::{
    PlatformSetupClock, PlatformSetupDiskSpace, PlatformSetupNetworkMonitoring, PlatformSetupTimings,
    SystemPlatformSetupClock,
};

use async_trait::async_trait;

use crate::{DaemonFeature, ShutdownStage};

/// Platform setup as a part of the daemon: a quit stops every live job, recorded as interrupted.
pub(crate) struct PlatformSetup(pub(crate) PlatformSetupService);

#[async_trait]
impl DaemonFeature for PlatformSetup {
    fn blocks_retirement(&self) -> bool {
        self.0.has_live_jobs()
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::PlatformSetup
    }

    async fn shutdown(&self) {
        self.0.cancel_all_for_shutdown().await;
    }
}
