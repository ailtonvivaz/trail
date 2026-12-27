//! The `crashes` topic.

use std::time::Duration;

use crate::observation_topics::support::Daemon;

#[tokio::test(start_paused = true)]
async fn without_crash_capture_the_topic_opens_and_stays_silent() {
    let daemon = Daemon::new();
    let mut events = daemon.subscribe(daemon.global("crashes")).await.unwrap();
    events.assert_quiet(Duration::from_secs(120)).await;
}
