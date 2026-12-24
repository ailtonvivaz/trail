mod descriptor;
mod discovery;
mod fake_usbmuxd;
#[cfg(target_os = "macos")]
mod frame;
#[cfg(not(target_os = "macos"))]
mod network_browser;
mod pairing;
mod provisioning;
mod readiness;
mod usbmuxd;

use std::time::Duration;

/// Polls `condition` for up to 2.5 s.
async fn eventually(condition: impl Fn() -> bool) -> bool {
    for _ in 0..250 {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    condition()
}

async fn pause(milliseconds: u64) {
    tokio::time::sleep(Duration::from_millis(milliseconds)).await;
}
