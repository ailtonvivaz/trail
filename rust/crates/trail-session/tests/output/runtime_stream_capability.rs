//! The screen stream of a Session: a long operation of the lease that opened it, ended by its
//! close, by the lease's release or by the generation's retirement, and the terminals that retire
//! the generation or end only the subscriber. Also the visual sample wait's deadline.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::{TrailError, TrailErrorCode};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    DevicePhysicalOrientation, InputCompletionPolicy, InputCompletionPolicyFields, PlatformScreenshot,
    PlatformVisualObservationSubscription, PlatformVisualSample, ScreenGeometry, ScreenPixelSize, ScreenStreamEpoch,
    SessionClientKind, SessionLifecycleState, SessionOwnerRequest, SynchronizationMode, SynchronizationSignal,
    SynchronizationTerminal, SynchronizationWaitRequest, visual_observation_limits,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamTerminal, ScreenStreamTerminalDisposition,
};

use crate::output::helpers::{png_header, rect};
use crate::output::support::{device_id, owner as session_owner, runtime_with, started_device};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        rect(0.0, 0.0, 100.0, 200.0),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    session_owner(SessionClientKind::Test, &format!("stream-{suffix}"), "stream.test", &format!("stream-{suffix}"))
}

fn visual_sample(fill: u8, sequence: u64) -> PlatformVisualSample {
    PlatformVisualSample::new(
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        sequence,
        geometry(),
        vec![fill; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap()
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture(
    subscription: Option<Arc<dyn PlatformScreenStreamSubscription>>,
    visual: Option<Arc<dyn PlatformVisualObservationSubscription>>,
) -> Fixture {
    let device = started_device(&device_id("stream-device"), "boot-stream");
    let screenshot = PlatformScreenshot::new(png_header(200, 400), geometry(), "a".repeat(64)).unwrap();
    let mut output = FakeOutputFixture::new(geometry(), screenshot, HashMap::new());
    output.screen_stream_subscription = subscription;
    output.visual_observation_subscription = visual;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        trail_base::DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        None,
        None,
    ));
    let harness = runtime_with(vec![adapter.clone()], 0).unwrap();
    Fixture { device, adapter, clock: harness.clock, runtime: harness.runtime }
}

async fn shutdown(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert!(fixture.adapter.resource_ledger().is_empty());
}

#[derive(Default)]
struct SubscriptionState {
    cancelled: bool,
    cancel_count: usize,
    terminal: Option<ScreenStreamTerminal>,
}

/// A stream that sends no media: it waits until it is cancelled or failed.
#[derive(Default)]
struct TestScreenStreamSubscription {
    state: Mutex<SubscriptionState>,
    changed: Notify,
}

impl TestScreenStreamSubscription {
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
impl PlatformScreenStreamSubscription for TestScreenStreamSubscription {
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

#[derive(Default)]
struct VisualState {
    latest_calls: usize,
    latest_cancellation_count: usize,
    subscription_cancel_count: usize,
    pending_latest: bool,
}

/// Answers its first `latest` at once; every later one waits until it is dropped or the
/// subscription is cancelled.
struct BlockingVisualSubscription {
    immediate: PlatformVisualSample,
    state: Mutex<VisualState>,
    calls: Notify,
    cancelled: Notify,
}

impl BlockingVisualSubscription {
    fn new(immediate: PlatformVisualSample) -> Self {
        Self { immediate, state: Mutex::new(VisualState::default()), calls: Notify::new(), cancelled: Notify::new() }
    }

    async fn wait_for_latest_calls(&self, count: usize) {
        loop {
            let called = self.calls.notified();
            if lock(&self.state).latest_calls >= count {
                return;
            }
            called.await;
        }
    }
}

/// Counts a pending `latest` that went away before it was answered.
struct PendingLatest<'a>(&'a Mutex<VisualState>);

impl Drop for PendingLatest<'_> {
    fn drop(&mut self) {
        let mut state = lock(self.0);
        if state.pending_latest {
            state.pending_latest = false;
            state.latest_cancellation_count += 1;
        }
    }
}

#[async_trait]
impl PlatformVisualObservationSubscription for BlockingVisualSubscription {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        let call = {
            let mut state = lock(&self.state);
            state.latest_calls += 1;
            state.latest_calls
        };
        self.calls.notify_waiters();
        if call == 1 {
            return Ok(self.immediate.clone());
        }
        let cancelled = self.cancelled.notified();
        lock(&self.state).pending_latest = true;
        let _pending = PendingLatest(&self.state);
        cancelled.await;
        lock(&self.state).pending_latest = false;
        Err(TrailError::new(TrailErrorCode::Cancelled, "The visual subscription was cancelled."))
    }

    fn cancel(&self) {
        lock(&self.state).subscription_cancel_count += 1;
        self.cancelled.notify_waiters();
    }
}

#[test]
fn stream_models_reject_an_invalid_epoch_sequence_or_payload() {
    assert!(ScreenStreamEpoch::new(0).is_err());
    let epoch = ScreenStreamEpoch::new(1).unwrap();
    let chunk = |sequence: u64, payload: Vec<u8>| {
        EncodedScreenChunk::new(
            ScreenStreamChunkKind::Keyframe,
            ScreenStreamCodec::H264,
            ScreenStreamFormat::Avcc,
            epoch,
            sequence,
            1,
            geometry(),
            payload.into(),
        )
    };
    assert!(chunk(0, vec![1]).is_err());
    assert!(chunk(1, Vec::new()).is_err());
    assert!(chunk(1, vec![1]).is_ok());
}

#[tokio::test]
async fn an_explicit_close_cancels_the_platform_subscription_once() {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("explicit-close")).await.unwrap();
    let stream = handle.access().open_screen_stream().await.unwrap();

    assert_eq!(subscription.cancel_count(), 0);
    stream.close().await;
    stream.close().await;
    assert_eq!(subscription.cancel_count(), 1);

    handle.close();
    assert_eq!(subscription.cancel_count(), 1);
    shutdown(&fixture).await;
}

#[tokio::test]
async fn releasing_the_owning_lease_cancels_an_open_stream() {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("lease-release")).await.unwrap();
    let stream = handle.access().open_screen_stream().await.unwrap();

    handle.close();
    assert_eq!(subscription.cancel_count(), 1);
    let idle = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(idle.refcount, 0);
    assert!(idle.owners.is_empty());

    stream.close().await;
    assert_eq!(subscription.cancel_count(), 1);
    shutdown(&fixture).await;
}

#[tokio::test]
async fn an_open_whose_caller_leaves_before_the_provider_answers_registers_nothing_and_keeps_the_session() {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle =
        fixture.runtime.open_session(&fixture.device.device_id, &owner("pre-registration-cancel")).await.unwrap();
    let provider = fixture.adapter.barrier(FakeSessionStage::Stream);
    provider.close();
    let opening = {
        let access = handle.access().clone();
        tokio::spawn(async move { access.open_screen_stream().await })
    };
    provider.wait_for_arrivals(1).await;

    opening.abort();
    assert!(opening.await.unwrap_err().is_cancelled());
    provider.open();

    // The subscription never reached the Session, so nothing of the open is left to cancel.
    assert_eq!(subscription.cancel_count(), 0);
    let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(preserved.state, SessionLifecycleState::Ready);
    assert_eq!(preserved.refcount, 1);
    assert_eq!(preserved.owners.len(), 1);

    handle.close();
    assert_eq!(subscription.cancel_count(), 0);
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_visual_sample_wait_is_deadline_bounded_and_leaves_no_child_operation_behind() {
    let visual = Arc::new(BlockingVisualSubscription::new(visual_sample(0, 1)));
    let fixture = fixture(None, Some(visual.clone()));
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("visual-deadline")).await.unwrap();
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Change);
    fields.signal = Some(SynchronizationSignal::Visual);
    fields.timeout_milliseconds = Some(50);
    fields.poll_interval_milliseconds = Some(10);
    fields.quiet_window_milliseconds = Some(20);
    let request =
        SynchronizationWaitRequest::new(None, InputCompletionPolicy::new(fields).unwrap(), None, None, None).unwrap();
    let waiting = {
        let access = handle.access().clone();
        tokio::spawn(async move { access.wait_for_synchronization(&request).await })
    };
    visual.wait_for_latest_calls(2).await;
    fixture.clock.wait_for_pending_sleeps(1).await;

    fixture.clock.advance_to(50_000_000);
    let result = waiting.await.unwrap().unwrap();

    assert_eq!(result.signal, SynchronizationSignal::Visual);
    assert_eq!(result.terminal, SynchronizationTerminal::TimedOut);
    assert_eq!(result.observation_count, 0);
    let (latest_cancellations, subscription_cancels, pending_latest) = {
        let state = lock(&visual.state);
        (state.latest_cancellation_count, state.subscription_cancel_count, state.pending_latest)
    };
    assert_eq!(latest_cancellations, 1);
    assert_eq!(subscription_cancels, 1);
    assert!(!pending_latest);
    assert_eq!(fixture.clock.pending_sleeps(), 0);

    handle.close();
    shutdown(&fixture).await;
}

#[tokio::test]
async fn retiring_a_generation_cancels_every_open_stream_before_the_connection_goes() {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("retirement")).await.unwrap();
    let stream = handle.access().open_screen_stream().await.unwrap();

    fixture.runtime.invalidate_session(
        &fixture.device.device_id,
        TrailError::new(TrailErrorCode::DeviceChanged, "Injected boot change."),
    );
    assert_eq!(subscription.cancel_count(), 1);

    stream.close().await;
    handle.close();
    shutdown(&fixture).await;
}

async fn a_terminal_producer_failure_retires_the_generation_before_reacquire(code: TrailErrorCode) {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle =
        fixture.runtime.open_session(&fixture.device.device_id, &owner(&format!("terminal-{code}"))).await.unwrap();
    let retired_generation = handle.access().generation();
    let stream = handle.access().open_screen_stream().await.unwrap();
    let teardown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    teardown.close();

    subscription
        .fail(ScreenStreamTerminal::producer_failure(TrailError::new(code, "Injected terminal producer failure.")));
    let terminal = stream.next().await.expect_err("A terminal producer failure should be surfaced.");
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    assert_eq!(terminal.error.code, code);

    teardown.wait_for_arrivals(1).await;
    let retiring = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(retiring.generation, retired_generation);
    assert_eq!(retiring.state, SessionLifecycleState::Retiring);
    assert_eq!(retiring.refcount, 0);
    assert!(retiring.owners.is_empty());
    assert_eq!(retiring.last_failure, Some(code));
    assert_eq!(subscription.cancel_count(), 1);

    teardown.open();
    let replacement =
        fixture.runtime.open_session(&fixture.device.device_id, &owner(&format!("replacement-{code}"))).await.unwrap();
    assert_eq!(replacement.access().generation(), retired_generation + 1);
    stream.close().await;
    handle.close();
    replacement.close();
    assert_eq!(subscription.cancel_count(), 1);
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_device_change_on_the_stream_retires_the_generation_before_reacquire() {
    a_terminal_producer_failure_retires_the_generation_before_reacquire(TrailErrorCode::DeviceChanged).await;
}

#[tokio::test]
async fn a_lost_host_transport_on_the_stream_retires_the_generation_before_reacquire() {
    a_terminal_producer_failure_retires_the_generation_before_reacquire(TrailErrorCode::HostTransportUnavailable).await;
}

#[tokio::test]
async fn a_subscriber_terminal_releases_only_its_operation_and_keeps_the_generation() {
    let subscription = Arc::new(TestScreenStreamSubscription::default());
    let fixture = fixture(Some(subscription.clone()), None);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("cancelled-terminal")).await.unwrap();
    let stream = handle.access().open_screen_stream().await.unwrap();

    subscription.fail(ScreenStreamTerminal::subscriber_failure(TrailError::new(
        TrailErrorCode::Cancelled,
        "Injected consumer cancellation.",
    )));
    let terminal = stream.next().await.expect_err("A cancelled subscription should surface cancellation.");
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::SubscriberFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::Cancelled);

    let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(preserved.state, SessionLifecycleState::Ready);
    assert_eq!(preserved.generation, handle.access().generation());
    assert_eq!(preserved.refcount, 1);
    assert_eq!(preserved.last_failure, None);
    assert_eq!(subscription.cancel_count(), 1);

    let peer =
        fixture.runtime.open_session(&fixture.device.device_id, &owner("after-subscriber-terminal")).await.unwrap();
    assert_eq!(peer.access().generation(), handle.access().generation());
    stream.close().await;
    peer.close();
    handle.close();
    assert_eq!(subscription.cancel_count(), 1);
    shutdown(&fixture).await;
}

#[tokio::test]
async fn a_missing_stream_fails_typed_without_retiring_the_session() {
    let fixture = fixture(None, None);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("missing")).await.unwrap();

    let error = handle.access().open_screen_stream().await.expect_err("Opening a missing stream should fail.");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(preserved.state, SessionLifecycleState::Ready);
    assert_eq!(preserved.last_failure, None);

    handle.close();
    shutdown(&fixture).await;
}
