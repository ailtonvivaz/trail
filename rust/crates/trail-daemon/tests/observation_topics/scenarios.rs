//! The Scenario Run topic.

use std::time::Duration;

use crate::observation_topics::support::Daemon;

#[tokio::test(start_paused = true)]
async fn a_device_has_no_run_until_its_first_and_the_topic_refuses_parameters() {
    let daemon = Daemon::new();
    let mut runs = daemon.subscribe(daemon.of_device("scenarioRun")).await.unwrap();
    runs.assert_quiet(Duration::from_secs(120)).await;
    let (_, _, field) = daemon.refusal(daemon.of_device_with("scenarioRun", &[("runId", "1")])).await;
    assert_eq!(field.as_deref(), Some("params.runId"));
}
