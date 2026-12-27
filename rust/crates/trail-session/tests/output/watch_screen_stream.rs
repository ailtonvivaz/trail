//! Watching the screen of a Session this daemon has, for another Trail: changes nothing on it.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::{SharedClock, TrailError, TrailErrorCode};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    DevicePhysicalOrientation, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, SessionClientKind,
    SessionLifecycleState, SessionOwnerRequest,
};
use trail_session::testing::{FakeIdGenerator, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamEvent, ScreenStreamTerminal};

use crate::output::helpers::{png_header, rect};
use crate::output::support::{device_id, owner as session_owner, started_device, started_phone};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct SubscriptionState {
    cancelled: bool,
    cancel_count: usize,
    terminal: Option<ScreenStreamTerminal>,
}

/// A platform subscription that delivers nothing until it is cancelled or failed.
#[derive(Default)]
struct WatchedTestSubscription {
    state: Mutex<SubscriptionState>,
    changed: Notify,
}

impl WatchedTestSubscription {
    fn cancel_count(&self) -> usize {
        lock(&self.state).cancel_count
    }

    fn fail(&self, terminal: ScreenStreamTerminal) {
        {
            let mut state = lock(&self.state);
            if state.cancelled || state.terminal.is_some() {
                return;
            }
            state.terminal = Some(terminal);
        }
        self.changed.notify_waiters();
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for WatchedTestSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        loop {
            let changed = self.changed.notified();
            {
                let state = lock(&self.state);
                if let Some(terminal) = &state.terminal {
                    return Err(terminal.clone());
                }
                if state.cancelled {
                    return Ok(None);
                }
            }
            changed.await;
        }
    }

    fn request_keyframe(&self) {}

    fn cancel(&self) {
        {
            let mut state = lock(&self.state);
            if state.cancelled {
                return;
            }
            state.cancelled = true;
            state.cancel_count += 1;
        }
        self.changed.notify_waiters();
    }
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    subscription: Arc<WatchedTestSubscription>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture() -> Fixture {
    fixture_of("fake-ios-simulator", started_device(&device_id("watch-device"), "boot-watch"))
}

fn fixture_of(adapter_id: &str, device: DeviceDescriptor) -> Fixture {
    let geometry = ScreenGeometry::new(
        rect(0.0, 0.0, 100.0, 200.0),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap();
    let screenshot = PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap();
    let subscription = Arc::new(WatchedTestSubscription::default());
    let mut output = FakeOutputFixture::new(geometry, screenshot, HashMap::new());
    output.screen_stream_subscription = Some(subscription.clone());
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        adapter_id,
        device.device_id.namespace(),
        vec![device.clone()],
        Some(output),
        None,
        None,
    ));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-watch", vec![adapter.clone()]);
    configuration.policy = RuntimePolicy { idle_retention_nanoseconds: 10, ..RuntimePolicy::default() };
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    Fixture { device, adapter, clock, subscription, runtime }
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    session_owner(SessionClientKind::Test, &format!("watch-{suffix}"), "watch.test", &format!("watch-{suffix}"))
}

async fn shutdown(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.adapter.resource_ledger().is_empty());
}

#[tokio::test]
async fn watching_waits_for_a_session_opens_none_and_holds_no_lease_on_the_one_it_shows() {
    let fixture = fixture();
    let device_id = fixture.device.device_id.clone();
    let watching = {
        let (runtime, device_id) = (fixture.runtime.clone(), device_id.clone());
        tokio::spawn(async move { runtime.watch_screen_stream(&device_id).await })
    };

    let handle = fixture.runtime.open_session(&device_id, &owner("holder")).await.unwrap();
    let stream = watching.await.unwrap().unwrap();
    assert_eq!(stream.device_id, device_id);
    assert_eq!(stream.session_id, handle.access().session_id());
    assert_eq!(stream.generation, handle.access().generation());
    assert_eq!(fixture.adapter.create_count(), 1);
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.refcount, 1);
    let owners: Vec<&str> = snapshot.owners.iter().map(|owner| owner.client_instance_id.as_str()).collect();
    assert_eq!(owners, ["watch-holder"]);

    // No touches on a watch-only stream.
    assert!(stream.take_touches().unwrap().next().await.is_none());

    stream.close().await;
    assert_eq!(fixture.subscription.cancel_count(), 1);
    let after = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(after.state, SessionLifecycleState::Ready);
    assert_eq!(after.refcount, 1);

    handle.close();
    shutdown(&fixture).await;
}

#[tokio::test]
async fn idle_retirement_ignores_the_watcher_and_ends_its_stream() {
    let fixture = fixture();
    let device_id = fixture.device.device_id.clone();
    let handle = fixture.runtime.open_session(&device_id, &owner("idle")).await.unwrap();
    let stream = fixture.runtime.watch_screen_stream(&device_id).await.unwrap();

    handle.close();
    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();

    assert!(stream.next().await.unwrap().is_none());
    assert_eq!(fixture.subscription.cancel_count(), 1);
    assert_eq!(fixture.adapter.create_count(), 1);
    stream.close().await;
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_mirror_keeps_the_phone_it_shows_though_its_owner_does_not() {
    let fixture = fixture_of("fake-ios-device", started_phone("watch-phone", "boot-watch"));
    let device_id = fixture.device.device_id.clone();
    let command = fixture.runtime.open_session(&device_id, &owner("tap")).await.unwrap();
    let desktop = session_owner(SessionClientKind::Desktop, "watch-desktop", "mirror", "watch-desktop");
    let desktop = fixture.runtime.open_session(&device_id, &desktop).await.unwrap();
    let mirror = desktop.access().open_screen_stream().await.unwrap();
    command.close();

    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();
    desktop.access().ping().await.unwrap();
    assert_eq!(fixture.subscription.cancel_count(), 0);

    mirror.close().await;
    fixture.runtime.retire_idle_sessions();
    assert_eq!(desktop.access().ping().await.unwrap_err().code, TrailErrorCode::SessionStale);
    desktop.close();
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_failure_of_the_watched_stream_never_retires_the_session() {
    let fixture = fixture();
    let device_id = fixture.device.device_id.clone();
    let handle = fixture.runtime.open_session(&device_id, &owner("fail")).await.unwrap();
    let stream = fixture.runtime.watch_screen_stream(&device_id).await.unwrap();

    fixture.subscription.fail(ScreenStreamTerminal::producer_failure(TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "Injected producer failure.",
    )));
    assert!(stream.next().await.is_err());

    handle.access().ping().await.unwrap();
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.state, SessionLifecycleState::Ready);
    assert_eq!(snapshot.generation, handle.access().generation());
    assert_eq!(fixture.adapter.create_count(), 1);

    stream.close().await;
    handle.close();
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_wait_whose_caller_leaves_ends_and_creates_nothing() {
    let fixture = fixture();
    let watching = {
        let (runtime, device_id) = (fixture.runtime.clone(), fixture.device.device_id.clone());
        tokio::spawn(async move { runtime.watch_screen_stream(&device_id).await })
    };
    watching.abort();
    assert!(watching.await.is_err());
    assert_eq!(fixture.adapter.create_count(), 0);
    assert_eq!(fixture.subscription.cancel_count(), 0);
    shutdown(&fixture).await;
}
