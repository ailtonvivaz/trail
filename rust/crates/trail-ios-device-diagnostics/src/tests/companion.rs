use std::sync::Arc;
use std::time::Duration;

use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use trail_ios_device_contracts::{IosDeviceLogBatch, IosDeviceLogEntry, IosDeviceLogLines, IosDeviceServiceFailure};
use trail_session::{RuntimeCoordinator, SessionHandle};

use super::support::*;
use crate::{IosDeviceDiagnosticsClock, IosDeviceLogCompanion, IosDeviceToolsPolicy};

/// When the companion read its clock: the time since the start and the app lists read by then.
#[derive(Debug, PartialEq, Eq)]
struct ClockRead {
    elapsed: u64,
    installed_apps_reads: usize,
}

struct Harness {
    clock: TestClock,
    device: FakeDevice,
    runtime: Arc<RuntimeCoordinator>,
    handle: SessionHandle,
    companion: tokio::task::JoinHandle<()>,
}

fn script(processes: &[u32]) -> Script {
    Script {
        selected_application_id: Some("com.example.app".to_owned()),
        apps: vec![example_app()],
        processes: processes.iter().map(|pid| process(*pid, EXAMPLE_EXECUTABLE)).collect(),
        ..Script::default()
    }
}

impl Harness {
    async fn new(script: Script, reads: Option<UnboundedSender<ClockRead>>) -> Self {
        Self::with_idle(script, reads, Duration::from_secs(3600)).await
    }

    async fn with_idle(script: Script, reads: Option<UnboundedSender<ClockRead>>, idle: Duration) -> Self {
        let clock = TestClock::new(at(1_764_000_000));
        let device = FakeDevice::new(script);
        let runtime = runtime(FakeConnection { device: device.clone(), services_failure: None });
        let (time, counted) = (clock.clone(), device.clone());
        let now: IosDeviceDiagnosticsClock = Arc::new(move || {
            let instant = time.now();
            if let Some(reads) = &reads {
                let elapsed = instant.duration_since(at(1_764_000_000)).map_or(0, |span| span.as_secs());
                let installed_apps_reads = counted.record(|record| record.installed_apps_reads);
                // The test stopped listening: it has seen what it wanted.
                drop(reads.send(ClockRead { elapsed, installed_apps_reads }));
            }
            instant
        });
        let companion = IosDeviceLogCompanion::new(IosDeviceToolsPolicy::default(), Duration::from_secs(10), idle, now);
        let generations = runtime.session_generations(&device_id());
        let companion = tokio::spawn(async move { companion.run(generations).await });
        let handle = open_session(&runtime).await;
        Self { clock, device, runtime, handle, companion }
    }

    fn stream_pids(&self) -> Vec<Option<u32>> {
        self.device.record(|record| record.stream_pids.clone())
    }

    fn app_reads(&self) -> (usize, usize) {
        self.device.record(|record| (record.installed_apps_reads, record.process_reads))
    }

    fn first_log_close_count(&self) -> Option<usize> {
        self.device.record(|record| record.log_channels.first().map(|channel| channel.close_count()))
    }

    async fn finish(self) {
        self.handle.close();
        self.runtime.shutdown().await;
        self.companion.abort();
        if let Err(error) = self.companion.await {
            assert!(error.is_cancelled(), "{error}");
        }
    }
}

#[tokio::test]
async fn activity_does_not_resolve_again_while_the_stream_is_open() {
    let harness = Harness::new(script(&[412]), None).await;
    assert!(eventually(|| harness.stream_pids() == [Some(412)]).await);
    assert_eq!(harness.app_reads(), (1, 1));

    for _ in 0..3 {
        let before = harness.device.record(|record| record.selected_reads);
        harness.device.activity.fire();
        assert!(eventually(|| harness.device.record(|record| record.selected_reads) > before).await);
    }

    assert_eq!(harness.app_reads(), (1, 1));
    assert_eq!(harness.stream_pids(), [Some(412)]);
    assert_eq!(harness.device.record(|record| record.stream_lines.clone()), [IosDeviceLogLines::AllButDebug]);
    assert_eq!(harness.first_log_close_count(), Some(0));
    harness.finish().await;
}

#[tokio::test]
async fn clearing_the_selected_application_closes_the_stream_without_a_read() {
    let harness = Harness::new(script(&[412]), None).await;
    assert!(eventually(|| harness.stream_pids() == [Some(412)]).await);
    harness.device.script(|script| script.selected_application_id = None);
    harness.device.activity.fire();

    assert!(eventually(|| harness.first_log_close_count() == Some(1)).await);
    assert_eq!(harness.app_reads(), (1, 1));
    harness.finish().await;
}

#[tokio::test]
async fn an_app_selected_after_its_launch_is_followed_without_another_action() {
    let mut nothing_selected = script(&[412]);
    nothing_selected.selected_application_id = None;
    let harness = Harness::new(nothing_selected, None).await;
    assert!(eventually(|| harness.device.record(|record| record.selected_reads) > 0).await);
    assert!(harness.stream_pids().is_empty());

    harness.device.script(|script| script.selected_application_id = Some("com.example.app".to_owned()));
    harness.device.selections.fire();

    assert!(eventually(|| harness.stream_pids() == [Some(412)]).await);
    harness.finish().await;
}

#[tokio::test]
async fn a_failed_pid_reading_is_not_retried_within_the_cooldown() {
    let (sender, mut reads) = unbounded_channel();
    let mut failing = script(&[]);
    failing.resolve_failure = Some(IosDeviceServiceFailure::Timeout("appservice timed out".into()));
    let harness = Harness::new(failing, Some(sender)).await;
    let mut next = async || tokio::time::timeout(Duration::from_secs(5), reads.recv()).await.unwrap().unwrap();

    // The companion reads the clock when it records the failure and when it checks each activity.
    assert_eq!(next().await, ClockRead { elapsed: 0, installed_apps_reads: 1 });

    harness.clock.advance(5);
    harness.device.activity.fire();
    assert_eq!(next().await, ClockRead { elapsed: 5, installed_apps_reads: 1 });

    harness.clock.advance(5);
    harness.device.script(|script| {
        script.processes = vec![process(412, EXAMPLE_EXECUTABLE)];
        script.resolve_failure = None;
    });
    harness.device.activity.fire();
    assert_eq!(next().await, ClockRead { elapsed: 10, installed_apps_reads: 1 });

    assert!(eventually(|| harness.stream_pids() == [Some(412)]).await);
    assert_eq!(harness.app_reads(), (2, 1));
    harness.finish().await;
}

#[tokio::test]
async fn a_terminated_process_closes_the_old_stream_and_follows_the_relaunched_pid() {
    let harness = Harness::new(script(&[412]), None).await;
    assert!(eventually(|| harness.stream_pids() == [Some(412)] && harness.device.watched_pids() == [412]).await);

    harness.device.script(|script| script.processes = vec![process(500, EXAMPLE_EXECUTABLE)]);
    harness.device.terminate(412, 9, false);

    assert!(eventually(|| harness.stream_pids() == [Some(412), Some(500)]).await);
    assert_eq!(harness.first_log_close_count(), Some(1));
    assert_eq!(harness.app_reads(), (2, 2));
    harness.finish().await;
}

#[tokio::test]
async fn a_device_trail_stopped_using_is_followed_again_only_at_the_next_action() {
    let harness = Harness::with_idle(script(&[412]), None, Duration::from_millis(20)).await;
    assert!(eventually(|| harness.first_log_close_count() == Some(1)).await);
    assert_eq!(harness.stream_pids(), [Some(412)]);

    harness.device.activity.fire();
    assert!(eventually(|| harness.stream_pids() == [Some(412), Some(412)]).await);
    harness.finish().await;
}

#[tokio::test(start_paused = true)]
async fn a_touch_on_the_phone_keeps_following_and_other_lines_do_not() {
    let harness = Harness::with_idle(script(&[412]), None, Duration::from_secs(60)).await;
    assert!(eventually(|| harness.stream_pids() == [Some(412)]).await);
    let push = |category: &str| {
        let entry = IosDeviceLogEntry {
            subsystem: Some("com.apple.UIKit".into()),
            category: Some(category.into()),
            ..log_entry(412, "notice", "line")
        };
        harness.device.push_batch(&IosDeviceLogBatch { entries: vec![entry], dropped: 0, malformed: 0 });
    };

    push("EventDispatch");
    tokio::time::sleep(Duration::from_secs(70)).await;
    assert_eq!(harness.first_log_close_count(), Some(0));

    push("EventBus");
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(harness.first_log_close_count(), Some(1));
    harness.finish().await;
}
