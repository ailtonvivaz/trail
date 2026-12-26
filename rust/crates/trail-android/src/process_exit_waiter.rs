//! Waits for a host process that is not a child of this one to exit.

use std::time::Duration;

use trail_base::RuntimeClock;
use trail_host::identity::{IdentityEvidence, evidence, process_start_identity};

const INTERVAL: Duration = Duration::from_millis(100);

/// Whether process `pid` exists, including one this user may not inspect.
pub fn is_alive(pid: u32) -> bool {
    // With no identity to compare, the only proof of a mismatch is that the process is gone.
    pid != 0 && (process_start_identity(pid).is_some() || evidence(pid, "") != IdentityEvidence::MismatchProven)
}

/// `true` when `pid` exited (or was already gone), `false` on timeout. Cancelling is dropping the
/// future. It checks the process every 100 ms.
pub async fn wait_for_exit(pid: u32, timeout: Duration, clock: &dyn RuntimeClock) -> bool {
    let deadline = trail_base::monotonic_deadline(timeout, clock.now());
    loop {
        if !is_alive(pid) {
            return true;
        }
        let now = clock.now();
        if now >= deadline {
            return false;
        }
        let step = INTERVAL.min(Duration::from_nanos(deadline - now));
        clock.sleep_for(step).await;
    }
}
