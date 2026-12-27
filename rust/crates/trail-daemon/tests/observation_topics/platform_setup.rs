//! The `platformSetup` topic.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Buffering, DevicePlatform, EventStream, event_stream};
use trail_daemon_application::PlatformSetupStart;
use trail_device::{
    PlatformSetupEntry, PlatformSetupProgressSink, PlatformSetupProvider, PlatformSetupRunFailure,
    PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
};

use crate::observation_topics::support::Daemon;

/// A platform that needs one download, which holds until cancelled.
struct Provider;

#[async_trait]
impl PlatformSetupProvider for Provider {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    async fn detect(&self) -> PlatformSetupEntry {
        let mut entry = PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::NeedsAction);
        entry.plan = vec![PlatformSetupStep::new(PlatformSetupStepKind::Download)];
        entry
    }

    fn changes(&self) -> EventStream<()> {
        event_stream(Buffering::Newest(1)).1
    }

    async fn run(
        &self,
        _step: PlatformSetupStepKind,
        _input: PlatformSetupRunInput,
        _progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        std::future::pending().await
    }
}

#[tokio::test(start_paused = true)]
async fn the_topic_sends_the_snapshot_then_the_job_a_start_makes() {
    let daemon = Daemon::with_platform_setup(Arc::new(Provider));
    let mut setup = daemon.subscribe(daemon.global("platformSetup")).await.unwrap();
    let first = setup.next().await;
    assert_eq!(first["platforms"][0]["status"], "needs_action");
    assert_eq!(first["platforms"][0].get("job"), None);

    daemon.application.platform_setup().start(PlatformSetupStart::new(DevicePlatform::Ios, true)).await.unwrap();

    // Announced by the service's own signal; no timer reads it.
    setup.next_where(|value| value["platforms"][0].get("job").is_some()).await;
    daemon.application.platform_setup().cancel_all_for_shutdown().await;
}
