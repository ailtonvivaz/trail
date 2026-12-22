//! A daemon with no platform: the application and its operations over an empty Runtime, on a data
//! folder of the test's own.

use std::path::Path;

use trail_base::SharedClock;
use trail_daemon::boot::DaemonComposition;
use trail_daemon_application::DaemonApplicationConfiguration;
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};

pub async fn bare_composition(daemon_boot_id: &str, data_directory: &Path, clock: SharedClock) -> DaemonComposition {
    let runtime =
        DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new(daemon_boot_id, Vec::new())).unwrap();
    let mut configuration = DaemonApplicationConfiguration::new(
        runtime,
        data_directory.to_path_buf(),
        data_directory.join("device-frames"),
    );
    configuration.stream_clock = clock;
    DaemonComposition::assemble(configuration, Vec::new()).await
}
