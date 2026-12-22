//! Platform setup: what each platform lacks, and the jobs that set it up.

use crate::{DaemonApplication, PlatformSetupService};

impl DaemonApplication {
    /// Detection, jobs and cancels, the same for every surface. A job belongs to the daemon, not
    /// to the request that started it.
    pub fn platform_setup(&self) -> &PlatformSetupService {
        &self.platform_setup
    }
}
