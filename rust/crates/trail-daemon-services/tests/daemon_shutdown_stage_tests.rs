use std::sync::Arc;
use std::time::Duration;

use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_daemon_services::DaemonShutdownStage;
use trail_logging::{Area, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "tests");

#[tokio::test]
async fn a_stage_that_finishes_returns_its_value() {
    let clock: SharedClock = Arc::new(ContinuousRuntimeClock);

    let value = DaemonShutdownStage::run("finishes", Duration::from_secs(30), &clock, &LOG, async { 7 }).await;

    assert_eq!(value, Some(7));
}

#[tokio::test]
async fn a_stage_that_never_resumes_is_abandoned_at_its_deadline() {
    let clock: SharedClock = Arc::new(ContinuousRuntimeClock);

    let stuck = std::future::pending::<i32>();
    let value = DaemonShutdownStage::run("stuck", Duration::from_millis(100), &clock, &LOG, stuck).await;

    assert_eq!(value, None);
}
