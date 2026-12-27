//! The `captures` topic.

use std::time::Duration;

use serde_json::json;

use crate::observation_topics::support::Daemon;

#[tokio::test(start_paused = true)]
async fn an_empty_gallery_is_read_on_subscribe_and_stays_quiet() {
    let daemon = Daemon::new();
    let mut captures = daemon.subscribe(daemon.global("captures")).await.unwrap();
    assert_eq!(captures.next().await["captures"], json!([]));
    captures.assert_quiet(Duration::from_secs(600)).await;
}
