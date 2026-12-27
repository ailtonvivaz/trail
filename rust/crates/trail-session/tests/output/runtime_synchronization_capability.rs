//! Waits and action completion through a Session.
//!
//! Every fixture runs on a fake clock: time moves only when a test advances it, to the exact
//! instants the synchronization loop sleeps until.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{DeviceNamespace, RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    ActionReceipt, ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, InputAction,
    InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputDuration, InputOutcome,
    InputResolution, InputResolutionMethod, PerceptionRequest, PerceptionRole, PhysicalInputAction,
    PlatformActionResult, PlatformElementInputAction, PlatformInputAction, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, PlatformVisualObservationSubscription, PlatformVisualSample,
    ScreenStreamEpoch, SessionClientKind, SessionOperationKind, SessionOwnerRequest, SynchronizationMode,
    SynchronizationResult, SynchronizationSignal, SynchronizationTerminal, SynchronizationWaitRequest,
    visual_observation_limits,
};
use trail_session::testing::{
    FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault,
};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator};

use crate::output::helpers::{center_tap, geometry, png_header, point, rect, request};
use crate::output::support::{device_id, owner as session_owner, runtime_with, started_device};

const APPLICATION_ID: &str = "app.trail.fixture";

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
    clock: Arc<FakeRuntimeClock>,
    baseline: PlatformPerceptionObservation,
}

fn fixture() -> Fixture {
    fixture_with(|_| None)
}

/// A runtime whose fake screen offers the visual subscription `subscription` makes from its clock.
fn fixture_with(
    subscription: impl FnOnce(Arc<FakeRuntimeClock>) -> Option<Arc<dyn PlatformVisualObservationSubscription>>,
) -> Fixture {
    let device = started_device(&device_id("sync-device"), "boot-sync");
    let baseline = observation("Continue", 0.0);
    let geometry = baseline.geometry;
    let mut output = FakeOutputFixture::new(
        geometry,
        PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap(),
        HashMap::from([(APPLICATION_ID.to_owned(), baseline.clone())]),
    );
    let input = FakeInputFixture::with_operation(|action| {
        let resolution = match action {
            PlatformInputAction::Element(element) => {
                let target = match element {
                    PlatformElementInputAction::Tap { target, .. }
                    | PlatformElementInputAction::DoubleTap { target, .. }
                    | PlatformElementInputAction::LongPress { target, .. }
                    | PlatformElementInputAction::Type { target, .. }
                    | PlatformElementInputAction::Fill { target, .. } => target.clone(),
                };
                let mut resolution = InputResolution::new(InputResolutionMethod::NativeElement);
                resolution.target = Some(target);
                resolution
            }
            PlatformInputAction::Physical(_) => InputResolution::new(InputResolutionMethod::ExplicitPoint),
        };
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches: Vec::new(),
        })
    });
    // The runtime owns the clock, so the subscription that reads it is installed afterwards.
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        None,
        Some(input),
        None,
    ));
    let harness = runtime_with(vec![adapter.clone()], 0).unwrap();
    output.visual_observation_subscription = subscription(harness.clock.clone());
    adapter.set_output_fixture(Some(output));
    Fixture { device, adapter, runtime: harness.runtime, clock: harness.clock, baseline }
}

fn observation(label: &str, offset: f64) -> PlatformPerceptionObservation {
    let geometry = geometry();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "Button",
        rect(10.0 + offset, 20.0, 80.0, 44.0),
        true,
    );
    button.accessibility_identifier = Some("primary".to_owned());
    button.label = Some(label.to_owned());
    PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, button])
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    session_owner(
        SessionClientKind::Test,
        &format!("sync-{suffix}"),
        "synchronization.test",
        &format!("correlation-{suffix}"),
    )
}

async fn shutdown_and_expect_drained(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    assert_eq!(report.cleanup_failures, Vec::new());
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert!(fixture.adapter.resource_ledger().is_empty());
}

const fn milliseconds(value: u64) -> u64 {
    value * 1_000_000
}

fn action_id(suffix: u64) -> String {
    format!("00000000-0000-0000-0000-{suffix:012}")
}

fn visual_sample(fill: u8, sequence: u64) -> PlatformVisualSample {
    PlatformVisualSample::new(
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        sequence,
        observation("Visual", 0.0).geometry,
        vec![fill; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap()
}

/// `mode` polling every 10 ms with a 20 ms quiet window.
fn policy_fields(mode: SynchronizationMode, timeout_milliseconds: u64) -> InputCompletionPolicyFields {
    let mut fields = InputCompletionPolicyFields::mode(mode);
    fields.timeout_milliseconds = Some(timeout_milliseconds);
    fields.poll_interval_milliseconds = Some(10);
    fields.quiet_window_milliseconds = Some(20);
    fields
}

fn policy(fields: InputCompletionPolicyFields) -> InputCompletionPolicy {
    InputCompletionPolicy::new(fields).unwrap()
}

fn tap_primary(action_id: String, completion: InputCompletionPolicy) -> InputActionRequest {
    let query = ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("primary".to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap();
    let action = ElementInputAction::Tap { application: ApplicationTarget::identifier(APPLICATION_ID).unwrap(), query };
    request(action_id, InputAction::Element(Box::new(action)), completion)
}

fn physical(action_id: String, action: PhysicalInputAction, completion: InputCompletionPolicy) -> InputActionRequest {
    request(action_id, InputAction::Physical(action), completion)
}

fn center() -> PhysicalInputAction {
    PhysicalInputAction::Tap { point: point(0.5, 0.5) }
}

fn upward_swipe() -> PhysicalInputAction {
    PhysicalInputAction::Swipe {
        from: point(0.5, 0.7),
        to: point(0.5, 0.3),
        duration: InputDuration::new(350).unwrap(),
    }
}

fn with_access<T, F, Fut>(
    fixture: &Fixture,
    suffix: &'static str,
    operation: F,
) -> impl Future<Output = TrailResult<T>> + Send + 'static
where
    T: Send + 'static,
    F: Fn(DeviceSessionAccess) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = TrailResult<T>> + Send + 'static,
{
    let runtime = fixture.runtime.clone();
    let device_id = fixture.device.device_id.clone();
    async move { runtime.with_session(&device_id, &owner(suffix), SessionOperationKind::Change, operation).await }
}

fn perform(
    fixture: &Fixture,
    suffix: &'static str,
    request: InputActionRequest,
) -> impl Future<Output = TrailResult<ActionReceipt>> + Send + 'static {
    with_access(fixture, suffix, move |access| {
        let request = request.clone();
        async move { access.perform_input(request).await }
    })
}

fn stages(fixture: &Fixture) -> Vec<FakeSessionStage> {
    fixture.adapter.recorded_events().iter().map(|event| event.stage).collect()
}

fn count(fixture: &Fixture, stage: FakeSessionStage) -> usize {
    stages(fixture).into_iter().filter(|recorded| *recorded == stage).count()
}

#[tokio::test]
async fn explicit_wait_reuses_the_synchronization_engine() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("wait")).await.unwrap();
    let baseline = handle
        .access()
        .capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID).unwrap()))
        .await
        .unwrap();
    let changed = observation("Changed", 0.0);
    fixture.adapter.set_perception_sequence(vec![fixture.baseline.clone(), changed], APPLICATION_ID);
    let wait = SynchronizationWaitRequest::new(
        Some(APPLICATION_ID.to_owned()),
        policy(policy_fields(SynchronizationMode::Change, 100)),
        Some(baseline.reference()),
        None,
        None,
    )
    .unwrap();

    let result = handle.access().wait_for_synchronization(&wait).await.unwrap();
    assert_eq!(result.terminal, SynchronizationTerminal::Changed);
    assert_eq!(result.baseline.unwrap().snapshot_id, baseline.snapshot_id);
    assert_ne!(result.terminal_snapshot.unwrap().semantic_fingerprint, baseline.semantic_fingerprint);

    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_mutation_invalidates_an_older_observation_reference() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("stale")).await.unwrap();
    let snapshot = handle
        .access()
        .capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID).unwrap()))
        .await
        .unwrap();
    handle.access().perform_input(center_tap(action_id(9))).await.unwrap();
    let wait = SynchronizationWaitRequest::new(
        Some(APPLICATION_ID.to_owned()),
        policy(policy_fields(SynchronizationMode::Change, 100)),
        Some(snapshot.reference()),
        None,
        None,
    )
    .unwrap();

    let error = handle.access().wait_for_synchronization(&wait).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ObservationStale);
    assert!(error.retryable);

    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn synchronized_element_action_grounds_dispatches_once_and_settles_in_one_session() {
    let fixture = fixture();
    let changed = observation("Done", 24.0);
    fixture.adapter.set_perception_sequence(
        vec![fixture.baseline.clone(), changed.clone(), changed.clone(), changed],
        APPLICATION_ID,
    );
    let request = tap_primary(action_id(1), policy(policy_fields(SynchronizationMode::Settled, 5_000)));

    let action = tokio::spawn(perform(&fixture, "settled", request));
    // The first read changes; the next wakes on the poll, the last closes the quiet window.
    fixture.clock.advance_to_sleep_until(milliseconds(10)).await;
    fixture.clock.advance_to_sleep_until(milliseconds(20)).await;
    let receipt = action.await.unwrap().unwrap();

    assert_eq!(receipt.outcome, InputOutcome::Performed);
    let synchronization = receipt.synchronization.unwrap();
    assert_eq!(synchronization.terminal, SynchronizationTerminal::Settled);
    assert!(synchronization.changed);
    assert_eq!(synchronization.observation_count, 3);
    let target = receipt.resolution.unwrap().target.unwrap();
    assert_eq!(target.accessibility_identifier.as_deref(), Some("primary"));
    assert_eq!(target.stable_id, None);
    let stages = stages(&fixture);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    let baseline_index = stages.iter().position(|stage| *stage == FakeSessionStage::Perception).unwrap();
    let input_index = stages.iter().position(|stage| *stage == FakeSessionStage::Input).unwrap();
    assert!(baseline_index < input_index);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn no_semantic_change_returns_timed_out_without_repeating_the_action() {
    let fixture = fixture();
    fixture.adapter.set_perception_sequence(vec![fixture.baseline.clone()], APPLICATION_ID);
    let mut fields = policy_fields(SynchronizationMode::Change, 30);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    let request = physical(action_id(2), center(), policy(fields));

    let action = tokio::spawn(perform(&fixture, "timeout", request));
    // Two unchanged polls, then the 30 ms deadline.
    for wake in [10, 20, 30] {
        fixture.clock.advance_to_sleep_until(milliseconds(wake)).await;
    }
    let receipt = action.await.unwrap().unwrap();

    assert_eq!(receipt.outcome, InputOutcome::Performed);
    let ended = receipt.synchronization.unwrap();
    assert_eq!(ended.terminal, SynchronizationTerminal::TimedOut);
    assert!(!ended.changed);
    assert_eq!(ended.observation_count, 3);
    // Reads completed after the action, so the screen it ended on is one a scroll can use; a
    // wait that failed before its first read holds only the screen from before the action.
    assert_eq!(ended.snapshot_after_settling(), ended.terminal_snapshot.as_deref());
    let mut before_any_read =
        SynchronizationResult::new(SynchronizationMode::Settled, SynchronizationTerminal::TimedOut, ended.timing);
    before_any_read.terminal_snapshot = ended.terminal_snapshot.clone();
    assert_eq!(before_any_read.snapshot_after_settling(), None);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_generation_retiring_while_a_dispatched_action_settles_still_reports_the_action_performed() {
    let fixture = fixture();
    let changed = observation("Next", 24.0);
    fixture.adapter.set_perception_sequence(
        vec![fixture.baseline.clone(), changed.clone(), changed.clone(), changed],
        APPLICATION_ID,
    );
    let mut fields = policy_fields(SynchronizationMode::Settled, 5_000);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    let request = physical(action_id(7), center(), policy(fields));
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("retired-settle")).await.unwrap();
    let generation = handle.access().generation();
    let input = fixture.adapter.barrier(FakeSessionStage::Input);
    let perception = fixture.adapter.barrier(FakeSessionStage::Perception);
    input.close();

    let action = {
        let access = handle.access().clone();
        tokio::spawn(async move { access.perform_input(request).await })
    };
    input.wait_for_arrivals(1).await;
    // The baseline read is done; the first post-action read stalls.
    perception.close();
    input.open();
    perception.wait_for_arrivals(2).await;

    fixture.runtime.invalidate_session(
        &fixture.device.device_id,
        TrailError::new(TrailErrorCode::RunnerUnavailable, "Injected retirement."),
    );
    perception.open();

    let receipt = action.await.unwrap().unwrap();
    assert_eq!(receipt.outcome, InputOutcome::Performed);
    assert_eq!(receipt.generation, generation);
    let synchronization = receipt.synchronization.unwrap();
    assert_eq!(synchronization.terminal, SynchronizationTerminal::Failed);
    assert_eq!(synchronization.failure_code, Some(TrailErrorCode::SessionStale));
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn accessibility_element_input_never_touches_perception_so_a_blocked_runner_cannot_stop_it() {
    let fixture = fixture();
    // A Mac whose Xcode is behind its simulator refuses every Perception capture with this
    // error. The accessibility path resolves on the host and must not depend on it.
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(
            TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "Xcode 26.2 is selected, but this Mac's simulator comes from Xcode 27.0.",
            )
            .retryable(false),
        )),
        FakeSessionStage::Perception,
    );
    let request = tap_primary(action_id(5), InputCompletionPolicy::dispatch());

    let receipt = perform(&fixture, "accessibility-blocked-runner", request).await.unwrap();

    assert_eq!(receipt.outcome, InputOutcome::Performed);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    assert_eq!(count(&fixture, FakeSessionStage::Perception), 0);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn visual_physical_action_needs_no_application_or_perception_capture() {
    let subscription = Arc::new(VisualSampleScript::new(vec![visual_sample(0, 1), visual_sample(255, 2)]));
    let fixture = fixture_with(|_| Some(subscription.clone()));
    let mut fields = policy_fields(SynchronizationMode::Change, 5_000);
    fields.signal = Some(SynchronizationSignal::Visual);
    let request = physical(action_id(4), center(), policy(fields));

    let receipt = perform(&fixture, "visual", request).await.unwrap();

    let synchronization = receipt.synchronization.unwrap();
    assert_eq!(synchronization.signal, SynchronizationSignal::Visual);
    assert_eq!(synchronization.terminal, SynchronizationTerminal::Changed);
    assert_eq!(synchronization.baseline, None);
    assert!(synchronization.terminal_visual_observation.is_some());
    assert_eq!(subscription.cancel_count(), 1);
    assert_eq!(count(&fixture, FakeSessionStage::Visual), 1);
    assert_eq!(count(&fixture, FakeSessionStage::Perception), 0);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn best_effort_back_fails_when_the_screen_does_not_visibly_change() {
    let subscription = Arc::new(VisualSampleScript::new(vec![visual_sample(0, 1), visual_sample(0, 2)]));
    let fixture = fixture_with(|_| Some(subscription.clone()));
    let mut fields = policy_fields(SynchronizationMode::Change, 30);
    fields.signal = Some(SynchronizationSignal::Visual);
    let request = physical(action_id(5), PhysicalInputAction::Back { best_effort: true }, policy(fields));

    let action = tokio::spawn(perform(&fixture, "best-effort-back", request));
    // Two unchanged visual polls, then the 30 ms deadline. Each visual read also parks a
    // guard until that deadline, so the last step may release the read's guard or the
    // loop's sleep: both end the wait at the deadline with `timeout`.
    for wake in [10, 20, 30] {
        fixture.clock.advance_to_sleep_until(milliseconds(wake)).await;
    }
    let error = action.await.unwrap().expect_err("best-effort Back must not succeed without a visible change");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_visual_baseline_slower_than_the_wait_can_afford_is_dropped_and_the_action_still_settles_on_the_tree() {
    // Every visual sample takes 2 s against a 3 s wait. The baseline may take half of it, so the
    // visual signal is dropped before the gesture, instead of the action failing.
    let fixture = fixture_with(|clock| {
        Some(Arc::new(SlowVisualSubscription {
            clock,
            sample_nanoseconds: milliseconds(2_000),
            sample: visual_sample(0, 1),
        }))
    });
    let changed = observation("Done", 24.0);
    fixture.adapter.set_perception_sequence(
        vec![fixture.baseline.clone(), changed.clone(), changed.clone(), changed],
        APPLICATION_ID,
    );
    let mut fields = policy_fields(SynchronizationMode::Settled, 3_000);
    fields.signal = Some(SynchronizationSignal::SemanticAndVisual);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    let request = physical(action_id(6), upward_swipe(), policy(fields));

    let action = tokio::spawn(perform(&fixture, "slow-baseline", request));
    for wake in [1_500, 1_510, 1_520] {
        fixture.clock.advance_to_sleep_until(milliseconds(wake)).await;
    }
    let receipt = action.await.unwrap().unwrap();

    assert_eq!(receipt.outcome, InputOutcome::Performed);
    let synchronization = receipt.synchronization.unwrap();
    assert_eq!(synchronization.signal, SynchronizationSignal::Semantic);
    assert_eq!(synchronization.terminal, SynchronizationTerminal::Settled);
    assert!(synchronization.snapshot_after_settling().is_some());
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_visual_only_wait_whose_baseline_never_arrives_sends_nothing_and_keeps_the_session() {
    let fixture = fixture_with(|clock| {
        Some(Arc::new(SlowVisualSubscription {
            clock,
            sample_nanoseconds: milliseconds(4_000),
            sample: visual_sample(0, 1),
        }))
    });
    let mut fields = policy_fields(SynchronizationMode::Settled, 3_000);
    fields.signal = Some(SynchronizationSignal::Visual);
    let swipe = physical(action_id(7), upward_swipe(), policy(fields));
    let tap = center_tap(action_id(8));

    let action = tokio::spawn(with_access(&fixture, "slow-visual-only", move |access| {
        let (swipe, tap) = (swipe.clone(), tap.clone());
        async move {
            let failure = access.perform_input(swipe).await.err();
            // The same Session takes the next action: the slow sample did not retire it.
            Ok((failure, access.perform_input(tap).await?))
        }
    }));
    // The baseline may take half the 3 s wait.
    fixture.clock.advance_to_sleep_until(milliseconds(1_500)).await;
    let (failure, receipt) = action.await.unwrap().unwrap();

    let failure = failure.expect("the swipe fails");
    assert_eq!(failure.code, TrailErrorCode::Timeout);
    assert!(failure.details.iter().any(|detail| detail.key == "reason" && detail.value == "action_not_dispatched"));
    assert_eq!(receipt.outcome, InputOutcome::Performed);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn an_action_whose_screen_takes_longer_to_read_than_its_wait_sends_nothing_and_keeps_the_session() {
    let fixture = fixture();
    let mut fields = policy_fields(SynchronizationMode::Settled, 3_000);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    let swipe = physical(action_id(9), upward_swipe(), policy(fields));
    let tap = center_tap(action_id(10));
    let perception = fixture.adapter.barrier(FakeSessionStage::Perception);
    perception.close();

    let action = tokio::spawn(with_access(&fixture, "slow-reading", move |access| {
        let (swipe, tap) = (swipe.clone(), tap.clone());
        async move {
            let failure = access.perform_input(swipe).await.err();
            // The same Session takes the next action.
            Ok((failure, access.perform_input(tap).await?))
        }
    }));
    perception.wait_for_arrivals(1).await;
    fixture.clock.advance_by(milliseconds(3_000));
    perception.open();
    let (failure, receipt) = action.await.unwrap().unwrap();

    assert_eq!(failure.map(|failure| failure.code), Some(TrailErrorCode::Timeout));
    assert_eq!(receipt.outcome, InputOutcome::Performed);
    assert_eq!(count(&fixture, FakeSessionStage::Input), 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[derive(Default)]
struct ScriptState {
    index: usize,
    cancelled: bool,
    cancel_count: usize,
}

/// A visual subscription that hands out its samples in order, repeating the last.
struct VisualSampleScript {
    values: Vec<PlatformVisualSample>,
    state: Mutex<ScriptState>,
}

impl VisualSampleScript {
    fn new(values: Vec<PlatformVisualSample>) -> Self {
        Self { values, state: Mutex::default() }
    }

    fn cancel_count(&self) -> usize {
        self.state.lock().unwrap().cancel_count
    }
}

#[async_trait]
impl PlatformVisualObservationSubscription for VisualSampleScript {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        let mut state = self.state.lock().unwrap();
        if state.cancelled {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "The visual sample script was cancelled."));
        }
        let Some(last) = self.values.len().checked_sub(1) else {
            return Err(TrailError::new(TrailErrorCode::Internal, "Visual sample script is empty."));
        };
        let value = self.values[state.index.min(last)].clone();
        state.index += 1;
        Ok(value)
    }

    fn cancel(&self) {
        let mut state = self.state.lock().unwrap();
        if !state.cancelled {
            state.cancelled = true;
            state.cancel_count += 1;
        }
    }
}

/// A visual subscription whose every sample takes `sample_nanoseconds` of the injected clock.
struct SlowVisualSubscription {
    clock: Arc<FakeRuntimeClock>,
    sample_nanoseconds: u64,
    sample: PlatformVisualSample,
}

#[async_trait]
impl PlatformVisualObservationSubscription for SlowVisualSubscription {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        self.clock.sleep_until(self.clock.now() + self.sample_nanoseconds).await;
        Ok(self.sample.clone())
    }

    fn cancel(&self) {}
}
