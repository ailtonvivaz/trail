//! What each platform needs before it has a device, and the daemon's setup jobs.

use std::sync::Arc;
use std::time::Duration;

use trail_daemon_application::DaemonApplication;

use super::{CORRELATION, VERSION, global_state, signaled_feed};
use crate::observations::ObservationTopicDescriptor;

/// `platformSetup` (global, state): the same value as `GET /v0/platform-setup`. The setup service
/// signals each change (progress at most every 250 ms), so nothing is read on a timer.
pub(super) fn platform_setup(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("platformSetup", move |_| {
        let (signals, reading) = (application.clone(), application.clone());
        signaled_feed(
            "platformSetup",
            None,
            Duration::ZERO,
            move || signals.platform_setup().changes(),
            move || {
                let application = reading.clone();
                async move {
                    let snapshot = application.platform_setup().snapshot().await;
                    Ok(trail_wire::platform_setup_response(&snapshot, CORRELATION, VERSION))
                }
            },
        )
    })
}
