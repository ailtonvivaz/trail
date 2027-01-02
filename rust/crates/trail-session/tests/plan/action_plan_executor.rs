//! The executor on a real Session over the fake adapter: one app with a "Continue" button.
//!
//! The Session runs on a fake clock: time moves only when a test advances it, to the exact instants
//! the waits sleep until (reads take no time on the fake clock).

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_application::ApplicationOperationReceipt;
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, ElementGrounding, ElementInputAction, ElementMatchKind, ElementQuery,
    ElementQueryFields, ElementWaitCondition, ElementWaitOutcome, ElementWaitState, ElementWaitUntil, InputAction,
    InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputResolution, InputResolutionMethod,
    PerceptionRole, PlatformActionResult, PlatformInputAction, PlatformPerceptionNode, PlatformPerceptionObservation,
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect, ScrollRequest, ScrollResult,
    SessionCallConfirmation, SessionClientKind, SessionOperationKind, SynchronizationMode, SynchronizationResult,
    SynchronizationSignal, SynchronizationTerminal, SynchronizationTiming, SynchronizationWaitRequest, TapHitTest,
};
use trail_session::testing::{
    FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage,
};
use trail_session::{
    ActionPlan, ActionPlanApplicationOperation, ActionPlanExecutor, ActionPlanResult, ActionPlanResultVerdict,
    ActionPlanStep, ActionPlanStepCall, ActionPlanStepDetail, ActionPlanStepResultCode, ActionPlanStepResultVerdict,
    ActionStepPerformer, DeviceSessionAccess, RuntimeCoordinator, SecretMask,
};

use crate::plan::support::{owner, runtime_with, started_device};

const APPLICATION_ID: &str = "com.example.app";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn query(fields: ElementQueryFields) -> ElementQuery {
    ElementQuery::new(fields).unwrap()
}

fn labelled(label: &str) -> ElementQuery {
    query(ElementQueryFields { label: Some(label.to_owned()), ..ElementQueryFields::default() })
}

fn element_action(action: ElementInputAction) -> InputAction {
    InputAction::Element(Box::new(action))
}

// MARK: Steps

fn tap(label: &str, index: usize, timeout: Option<u64>, completion: Option<InputCompletionPolicy>) -> ActionPlanStep {
    let action = element_action(ElementInputAction::Tap {
        application: ApplicationTarget::identifier(APPLICATION_ID).unwrap(),
        query: labelled(label),
    });
    let mut step = ActionPlanStep::new(
        index,
        "tap",
        format!("tap \"{label}\""),
        ActionPlanStepCall::Input { action, completion, scroll_into_view: false, expect_screen_reader: None },
    );
    step.timeout_milliseconds = timeout;
    step
}

fn element_wait(value: &str) -> SynchronizationWaitRequest {
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Element);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    fields.timeout_milliseconds = Some(200);
    fields.poll_interval_milliseconds = Some(50);
    fields.quiet_window_milliseconds = Some(100);
    let condition = ElementWaitCondition::new(
        query(ElementQueryFields { value: Some(value.to_owned()), ..ElementQueryFields::default() }),
        ElementWaitUntil::Appears,
        None,
    )
    .unwrap();
    SynchronizationWaitRequest::new(
        Some(APPLICATION_ID.to_owned()),
        InputCompletionPolicy::new(fields).unwrap(),
        None,
        None,
        Some(condition),
    )
    .unwrap()
}

fn wait_for(value: &str, index: usize) -> ActionPlanStep {
    ActionPlanStep::new(index, "wait_for_element", "wait_for_element", ActionPlanStepCall::Wait(element_wait(value)))
}

fn assertion(value: &str, index: usize) -> ActionPlanStep {
    ActionPlanStep::new(
        index,
        "assert_element",
        "assert_element",
        ActionPlanStepCall::AssertElement(element_wait(value)),
    )
}

// MARK: Fixture

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
    clock: Arc<FakeRuntimeClock>,
}

fn fixture() -> Fixture {
    fixture_with(true, ElementGrounding::Platform)
}

fn fixture_with_button(initially_visible: bool) -> Fixture {
    fixture_with(initially_visible, ElementGrounding::Platform)
}

fn fixture_grounding(grounding: ElementGrounding) -> Fixture {
    fixture_with(true, grounding)
}

fn fixture_with(initially_visible: bool, grounding: ElementGrounding) -> Fixture {
    let device =
        started_device(&trail_base::DeviceId::new(DeviceNamespace::IosSimulator, "plan-device").unwrap(), "boot-plan");
    let viewport = ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap();
    let geometry =
        ScreenGeometry::new(viewport, Some(ScreenPixelSize::new(200, 400).unwrap()), 2.0, None, None, None).unwrap();
    let root = PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "Application", viewport, true);
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "Button",
        ScreenRect::new(10.0, 20.0, 80.0, 44.0).unwrap(),
        true,
    );
    button.accessibility_identifier = Some("primary".to_owned());
    button.label = Some("Continue".to_owned());
    let observation = PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, button]);
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    png.extend(*b"IHDR");
    png.extend([0, 0, 0, 200, 0, 0, 1, 144]);
    let screenshot = PlatformScreenshot::new(png, geometry, "a".repeat(64)).unwrap();
    let delayed = if initially_visible {
        None
    } else {
        let mut loading = observation.clone();
        loading.nodes.truncate(1);
        Some(vec![loading, observation.clone()])
    };
    let output =
        FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION_ID.to_owned(), observation)]));
    let mut input = FakeInputFixture::with_operation(|action| {
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        if let PlatformInputAction::Element(element) = action {
            resolution = InputResolution::new(InputResolutionMethod::NativeElement);
            resolution.target = Some(element.target().clone());
        }
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches: Vec::new(),
        })
    });
    input.element_grounding = grounding;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        Some(input),
        None,
    ));
    if let Some(sequence) = delayed {
        adapter.set_perception_sequence(sequence, APPLICATION_ID);
    }
    let harness = runtime_with(vec![adapter.clone()], 0).unwrap();
    Fixture { device, adapter, runtime: harness.runtime, clock: harness.clock }
}

impl Fixture {
    fn perception_reads(&self) -> usize {
        self.adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Perception).count()
    }

    fn input_details(&self) -> Vec<String> {
        self.adapter
            .recorded_events()
            .into_iter()
            .filter(|event| event.stage == FakeSessionStage::Input)
            .map(|event| event.detail)
            .collect()
    }

    async fn with_access<T, F, Fut>(&self, body: F) -> T
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = T>,
    {
        let owner = owner(SessionClientKind::Test, "action-plan", "plan.run", "action-plan");
        self.runtime
            .with_session(&self.device.device_id, &owner, SessionOperationKind::Change, |access| {
                let run = body(access);
                async move { Ok(run.await) }
            })
            .await
            .unwrap()
    }

    /// Runs `body` while moving the Session clock to each of `milliseconds` in turn, once a wait
    /// sleeps until exactly that instant: the list is the plan's timeline. A body that ends early
    /// (an error, fewer waits) returns at once; one that waits for an instant not in the list
    /// stops the test at its time limit.
    async fn stepping<T, Fut: Future<Output = T>>(&self, milliseconds: &[u64], body: Fut) -> T {
        let clock = self.clock.clone();
        let instants = milliseconds.to_vec();
        let advancing = tokio::spawn(async move {
            for instant in instants {
                clock.advance_to_sleep_until(instant * 1_000_000).await;
            }
        });
        let result = body.await;
        advancing.abort();
        result
    }

    /// The plan on the Session's own calls, with every result it published.
    async fn run(&self, plan: &ActionPlan, milliseconds: &[u64]) -> (ActionPlanResult, Vec<ActionPlanResult>) {
        let published = Arc::new(Mutex::new(Vec::new()));
        let result = self
            .stepping(
                milliseconds,
                self.with_access(|access| {
                    let (plan, published, clock) = (plan.clone(), published.clone(), self.clock.clone() as SharedClock);
                    async move {
                        ActionPlanExecutor::new(Arc::new(access), clock)
                            .run(&plan, &CancellationToken::new(), |result| {
                                lock(&published).push(result);
                                async {}
                            })
                            .await
                    }
                }),
            )
            .await;
        let published = lock(&published).clone();
        (result, published)
    }

    /// The plan through `performer`, built on the Session's own calls.
    async fn run_through<P, M>(&self, plan: &ActionPlan, milliseconds: &[u64], performer: M) -> ActionPlanResult
    where
        P: ActionStepPerformer + 'static,
        M: Fn(DeviceSessionAccess) -> (P, CancellationToken),
    {
        self
            .stepping(
                milliseconds,
                self.with_access(|access| {
                    let (performer, cancelled) = performer(access);
                    let (plan, clock) = (plan.clone(), self.clock.clone() as SharedClock);
                    async move {
                        ActionPlanExecutor::new(Arc::new(performer), clock).run(&plan, &cancelled, |_| async {}).await
                    }
                }),
            )
            .await
    }
}

fn verdicts(result: &ActionPlanResult) -> Vec<ActionPlanStepResultVerdict> {
    result.steps.iter().map(|step| step.verdict).collect()
}

// MARK: Order and stop

#[tokio::test]
async fn steps_run_in_order_and_the_first_failure_stops_the_plan_and_skips_the_rest() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![
        tap("Continue", 0, Some(300), None),
        assertion("Missing", 1),
        tap("Continue", 2, None, None),
    ]);
    // The tap: its target read at 0 and 100 ms, then its settle polls until 400 ms. The assertion:
    // polls every 50 ms until its 200 ms deadline.
    let (result, published) = fixture.run(&plan, &[100, 200, 300, 400, 450, 500, 550, 600]).await;

    assert_eq!(result.verdict, ActionPlanResultVerdict::Failed);
    assert_eq!(result.stopped_at, Some(1));
    assert_eq!(
        verdicts(&result),
        [
            ActionPlanStepResultVerdict::Passed,
            ActionPlanStepResultVerdict::Failed,
            ActionPlanStepResultVerdict::Skipped
        ]
    );
    assert_eq!(result.steps[1].code.as_deref(), Some(ActionPlanStepResultCode::ASSERTION_FAILED));
    assert!(result.steps[1].message.as_deref().unwrap().contains("notFound"));
    assert_eq!(fixture.input_details(), ["element:tap"]);
    assert!(result.synchronization.as_ref().unwrap().terminal_snapshot.is_some());
    assert_eq!(verdicts(published.first().unwrap()), [ActionPlanStepResultVerdict::Pending; 3]);
    assert_eq!(published.last(), Some(&result));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_step_waits_for_its_target_and_fails_with_the_waits_reason_before_any_input() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Missing", 0, Some(200), None)]);
    // The target read at 0, 100 and 200 ms (its deadline).
    let (result, _) = fixture.run(&plan, &[100, 200]).await;

    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::TargetNotFound.as_str()));
    assert!(result.steps[0].message.as_deref().unwrap().contains("was not actionable after 200 ms"));
    assert!(fixture.input_details().is_empty());
    fixture.runtime.shutdown().await;
}

/// Every element wait finds its target covered by the keyboard.
#[derive(Default)]
struct KeyboardCoverPerformer {
    calls: Mutex<Vec<String>>,
}

#[async_trait]
impl ActionStepPerformer for KeyboardCoverPerformer {
    async fn perform_input(&self, _: InputActionRequest) -> TrailResult<ActionReceipt> {
        lock(&self.calls).push("input".to_owned());
        Err(TrailError::new(TrailErrorCode::Internal, "Unexpected input."))
    }

    async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        lock(&self.calls).push(format!("wait {}", request.policy.timeout_milliseconds));
        let timing =
            SynchronizationTiming { first_change_nanoseconds: None, settle_nanoseconds: None, total_nanoseconds: 0 };
        let mut result = SynchronizationResult::new(request.policy.mode, SynchronizationTerminal::TimedOut, timing);
        result.observation_count = 1;
        result.element = request.element.as_ref().map(|condition| ElementWaitOutcome {
            until: condition.until,
            satisfied: false,
            state: ElementWaitState::Covered,
            matched_by: Some(ElementMatchKind::Exact),
            text_matched_by: None,
            candidate_count: 1,
            element: None,
            covered_by: Some("keyboard".to_owned()),
            system_owner: None,
        });
        Ok(result)
    }

    async fn scroll(&self, _: ScrollRequest) -> TrailResult<ScrollResult> {
        Err(TrailError::new(TrailErrorCode::Internal, "No scroll in this test."))
    }

    async fn perform_notification(&self, _: &trail_application::NotificationOperation) -> TrailResult<Option<bool>> {
        panic!("unexpected notification operation")
    }

    async fn perform_application_operation(
        &self,
        _: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        Err(TrailError::new(TrailErrorCode::Internal, "No app in this test."))
    }
}

#[tokio::test]
async fn a_keyboard_covering_the_target_blocks_the_step_without_sending_any_input() {
    let performer = Arc::new(KeyboardCoverPerformer::default());
    let plan = ActionPlan::new(vec![tap("Continue", 0, None, Some(InputCompletionPolicy::dispatch()))]);

    let executor = ActionPlanExecutor::new(performer.clone(), Arc::new(FakeRuntimeClock::new(0)));
    let result = executor.run(&plan, &CancellationToken::new(), |_| async {}).await;

    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::TargetNotActionable.as_str()));
    assert!(result.steps[0].message.as_deref().unwrap().contains("covered by keyboard"));
    assert!(!result.steps[0].effect_uncertain);
    assert_eq!(*lock(&performer.calls), ["wait 10000", "wait 3000"]);
}

/// Answers every input with the runtime's `stale_ref` refusal and records what was called before
/// it.
#[derive(Default)]
struct StaleReferencePerformer {
    calls: Mutex<Vec<String>>,
}

impl StaleReferencePerformer {
    const MESSAGE: &'static str = "The referenced element is not on the screen any more.";
}

#[async_trait]
impl ActionStepPerformer for StaleReferencePerformer {
    async fn perform_input(&self, _: InputActionRequest) -> TrailResult<ActionReceipt> {
        lock(&self.calls).push("input".to_owned());
        Err(TrailError::new(TrailErrorCode::TargetNotFound, Self::MESSAGE).detail("reason", "stale_ref"))
    }

    async fn wait_for_synchronization(&self, _: &SynchronizationWaitRequest) -> TrailResult<SynchronizationResult> {
        lock(&self.calls).push("wait".to_owned());
        Err(TrailError::new(TrailErrorCode::Internal, "No screen in this test."))
    }

    async fn scroll(&self, _: ScrollRequest) -> TrailResult<ScrollResult> {
        Err(TrailError::new(TrailErrorCode::Internal, "No scroll in this test."))
    }

    async fn perform_notification(&self, _: &trail_application::NotificationOperation) -> TrailResult<Option<bool>> {
        panic!("unexpected notification operation")
    }

    async fn perform_application_operation(
        &self,
        _: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        Err(TrailError::new(TrailErrorCode::Internal, "No app in this test."))
    }
}

#[tokio::test]
async fn a_reference_goes_straight_to_its_action_which_answers_stale_ref_with_no_implicit_wait() {
    let performer = Arc::new(StaleReferencePerformer::default());
    let action = element_action(ElementInputAction::Tap {
        application: ApplicationTarget::identifier(APPLICATION_ID).unwrap(),
        query: query(ElementQueryFields {
            label: Some("Gone".to_owned()),
            stable_id: Some("gone-element".to_owned()),
            ..ElementQueryFields::default()
        }),
    });
    let mut step = ActionPlanStep::new(
        0,
        "tap",
        "tap @e9",
        ActionPlanStepCall::Input { action, completion: None, scroll_into_view: false, expect_screen_reader: None },
    );
    step.timeout_milliseconds = Some(10_000);

    let executor = ActionPlanExecutor::new(performer.clone(), Arc::new(FakeRuntimeClock::new(0)));
    let result = executor.run(&ActionPlan::new(vec![step]), &CancellationToken::new(), |_| async {}).await;

    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::TargetNotFound.as_str()));
    assert_eq!(result.steps[0].message.as_deref(), Some(StaleReferencePerformer::MESSAGE));
    // Then only the final screen read.
    assert_eq!(*lock(&performer.calls), ["input", "wait"]);
}

#[tokio::test]
async fn a_screen_wait_that_settles_passes() {
    let fixture = fixture();
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Settled);
    fields.signal = Some(SynchronizationSignal::Semantic);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    fields.timeout_milliseconds = Some(2_000);
    fields.poll_interval_milliseconds = Some(10);
    fields.quiet_window_milliseconds = Some(30);
    let request = SynchronizationWaitRequest::new(
        Some(APPLICATION_ID.to_owned()),
        InputCompletionPolicy::new(fields).unwrap(),
        None,
        None,
        None,
    )
    .unwrap();
    let step = ActionPlanStep::new(0, "wait_for_settled", "wait_for_settled", ActionPlanStepCall::Wait(request));

    let (result, _) = fixture.run(&ActionPlan::new(vec![step]), &[10, 20, 30]).await;

    assert_eq!(result.steps[0].verdict, ActionPlanStepResultVerdict::Passed, "{:?}", result.steps[0].message);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_unmet_wait_is_sync_timeout() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![wait_for("Never", 0)]);
    let (waited, _) = fixture.run(&plan, &[50, 100, 150, 200]).await;
    assert_eq!(waited.steps[0].code.as_deref(), Some(ActionPlanStepResultCode::SYNC_TIMEOUT));
    fixture.runtime.shutdown().await;
}

// MARK: Settle

#[tokio::test]
async fn an_input_step_without_completion_waits_for_the_screen_to_settle() {
    let fixture = fixture();
    // The fake screen never changes after the tap, so the settle ends at the step's timeout.
    let plan = ActionPlan::new(vec![tap("Continue", 0, Some(300), None)]);
    let (result, _) = fixture.run(&plan, &[100, 200, 300, 400]).await;

    let Some(ActionPlanStepDetail::Input(receipt)) = &result.steps[0].detail else { panic!("No receipt") };
    assert_eq!(
        receipt.synchronization.as_ref().map(|synchronization| synchronization.mode),
        Some(SynchronizationMode::Settled)
    );
    assert_eq!(result.steps[0].verdict, ActionPlanStepResultVerdict::Passed);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_steps_own_completion_is_kept() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Continue", 0, None, Some(InputCompletionPolicy::dispatch()))]);
    // The target read at 0 and 100 ms; the input does not settle.
    let (result, _) = fixture.run(&plan, &[100]).await;

    let Some(ActionPlanStepDetail::Input(receipt)) = &result.steps[0].detail else { panic!("No receipt") };
    assert!(receipt.synchronization.is_none());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_step_grounds_on_the_reading_its_wait_proved_actionable() {
    let fixture = fixture_grounding(ElementGrounding::Runtime);
    let plan = ActionPlan::new(vec![tap("Continue", 0, None, Some(InputCompletionPolicy::dispatch()))]);
    // The target read at 0 and 100 ms; nothing changed the device since, so the tap reads no more.
    let (result, _) = fixture.run(&plan, &[100]).await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Passed]);
    assert_eq!(fixture.input_details(), ["element:tap"]);
    assert_eq!(fixture.perception_reads(), 2);
    fixture.runtime.shutdown().await;
}

/// The screen with one text field, `search`, and while `closing` a second one with the same
/// identifier sliding off below the screen (the field of the list that is closing).
fn search_screen(closing: bool) -> PlatformPerceptionObservation {
    let viewport = ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap();
    let geometry =
        ScreenGeometry::new(viewport, Some(ScreenPixelSize::new(200, 400).unwrap()), 2.0, None, None, None).unwrap();
    let mut nodes =
        vec![PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "Application", viewport, true)];
    let mut frames = vec![ScreenRect::new(10.0, 20.0, 80.0, 30.0).unwrap()];
    if closing {
        frames.push(ScreenRect::new(10.0, 520.0, 80.0, 30.0).unwrap());
    }
    for (index, frame) in frames.into_iter().enumerate() {
        let mut field =
            PlatformPerceptionNode::new(index + 1, Some(0), PerceptionRole::TextField, "TextField", frame, true);
        field.accessibility_identifier = Some("search".to_owned());
        nodes.push(field);
    }
    PlatformPerceptionObservation::new(APPLICATION_ID, geometry, nodes)
}

/// `type_text` into the `search` field, sent without waiting for the screen to settle.
fn type_into_search() -> ActionPlanStep {
    let action = element_action(ElementInputAction::Type {
        application: ApplicationTarget::identifier(APPLICATION_ID).unwrap(),
        query: query(ElementQueryFields {
            accessibility_identifier: Some("search".to_owned()),
            role: Some(PerceptionRole::TextField),
            ..ElementQueryFields::default()
        }),
        text: "Ada".to_owned(),
    });
    ActionPlanStep::new(
        0,
        "type_text",
        "type_text",
        ActionPlanStepCall::Input {
            action,
            completion: Some(InputCompletionPolicy::dispatch()),
            scroll_into_view: false,
            expect_screen_reader: None,
        },
    )
}

#[tokio::test]
async fn a_text_step_whose_waited_screen_has_no_single_editor_waits_and_grounds_again() {
    let fixture = fixture_grounding(ElementGrounding::Runtime);
    fixture
        .adapter
        .set_perception_sequence(vec![search_screen(true), search_screen(true), search_screen(false)], APPLICATION_ID);
    let step = type_into_search();
    // The target reads actionable at 0 and 100 ms with the closing field still in the tree, where two
    // fields carry its identifier and neither can be told apart as the one that takes the text. Nothing
    // is sent; the step waits again (reads at 100 and 200 ms, the field alone) and types.
    let (result, _) = fixture.run(&ActionPlan::new(vec![step]), &[100, 200]).await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Passed]);
    assert_eq!(fixture.input_details(), ["element:type"]);
    assert_eq!(fixture.perception_reads(), 4);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_text_step_whose_screen_stays_without_a_single_editor_fails_with_that_error() {
    let fixture = fixture_grounding(ElementGrounding::Runtime);
    fixture.adapter.set_perception_sequence(vec![search_screen(true)], APPLICATION_ID);
    // Actionable at 0 and 100 ms, nothing sent; the wait again reads at 100 and 200 ms the very screen
    // the action could not ground on, so the step stops there with the action's own error.
    let (result, _) = fixture.run(&ActionPlan::new(vec![type_into_search()]), &[100, 200]).await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Failed]);
    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::TargetNotActionable.as_str()));
    assert_eq!(fixture.input_details(), Vec::<String>::new());
    assert_eq!(fixture.perception_reads(), 4);
    fixture.runtime.shutdown().await;
}

// MARK: Uncertain effects and cancellation

/// The Session's own calls, with input replaced by a failure or followed by a cancellation.
struct InterferingPerformer {
    base: DeviceSessionAccess,
    on_input: Interference,
}

enum Interference {
    Fail(TrailError),
    /// The first input fails; the next ones run.
    FailOnce(Mutex<Option<TrailError>>),
    /// The input runs, then the plan's caller cancels it.
    Cancel(CancellationToken),
    /// The input runs, and has to say that its step ends then.
    EndsAt(u64),
}

#[async_trait]
impl ActionStepPerformer for InterferingPerformer {
    async fn perform_input(&self, request: InputActionRequest) -> TrailResult<ActionReceipt> {
        match &self.on_input {
            Interference::Fail(error) => Err(error.clone()),
            Interference::FailOnce(error) => {
                let error = lock(error).take();
                match error {
                    Some(error) => Err(error),
                    None => self.base.perform_input(request).await,
                }
            }
            Interference::EndsAt(deadline) => {
                assert_eq!(request.deadline, Some(*deadline));
                self.base.perform_input(request).await
            }
            Interference::Cancel(cancelled) => {
                let receipt = self.base.perform_input(request).await?;
                cancelled.cancel();
                Ok(receipt)
            }
        }
    }

    async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        self.base.wait_for_synchronization(request).await
    }

    async fn scroll(&self, request: ScrollRequest) -> TrailResult<ScrollResult> {
        self.base.scroll(request).await
    }

    async fn perform_notification(&self, _: &trail_application::NotificationOperation) -> TrailResult<Option<bool>> {
        panic!("unexpected notification operation")
    }

    async fn perform_application_operation(
        &self,
        operation: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        ActionStepPerformer::perform_application_operation(&self.base, operation).await
    }
}

#[tokio::test]
async fn an_input_whose_outcome_is_unknown_stops_the_plan_as_uncertain_and_is_not_sent_again() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Continue", 0, None, None), tap("Continue", 1, None, None)]);
    let result = fixture
        .run_through(&plan, &[100], |access| {
            let failure = TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "Lost after dispatch.");
            (InterferingPerformer { base: access, on_input: Interference::Fail(failure) }, CancellationToken::new())
        })
        .await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Failed, ActionPlanStepResultVerdict::Skipped]);
    assert!(result.steps[0].effect_uncertain);
    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::ActionOutcomeUnknown.as_str()));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_step_stopped_by_a_screen_that_came_over_its_target_waits_again_and_taps() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Continue", 0, None, Some(InputCompletionPolicy::dispatch()))]);
    // Actionable at 0 and 100 ms, and a screen over it by the time of the tap. The screen is not in
    // the tree, so the reads at 100 and 200 ms are the same: only the wait knows that it left.
    let result = fixture
        .run_through(&plan, &[100, 200], |access| {
            let covered = TapHitTest::under_screen_error("node-1", None);
            let on_input = Interference::FailOnce(Mutex::new(Some(covered)));
            (InterferingPerformer { base: access, on_input }, CancellationToken::new())
        })
        .await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Passed]);
    assert_eq!(fixture.input_details(), ["element:tap"]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_input_knows_when_its_step_ends() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Continue", 0, Some(2_000), Some(InputCompletionPolicy::dispatch()))]);
    let result = fixture
        .run_through(&plan, &[100], |access| {
            (
                InterferingPerformer { base: access, on_input: Interference::EndsAt(2_000_000_000) },
                CancellationToken::new(),
            )
        })
        .await;

    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Passed]);
    fixture.runtime.shutdown().await;
}

fn cancelling(access: DeviceSessionAccess) -> (InterferingPerformer, CancellationToken) {
    let cancelled = CancellationToken::new();
    (InterferingPerformer { base: access, on_input: Interference::Cancel(cancelled.clone()) }, cancelled)
}

#[tokio::test]
async fn cancelling_between_steps_fails_the_next_one_as_cancelled_and_skips_the_rest() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![
        tap("Continue", 0, Some(300), None),
        tap("Continue", 1, None, None),
        tap("Continue", 2, None, None),
    ]);
    let result = fixture.run_through(&plan, &[100, 200, 300, 400], cancelling).await;

    assert_eq!(result.verdict, ActionPlanResultVerdict::Cancelled);
    assert_eq!(
        verdicts(&result),
        [
            ActionPlanStepResultVerdict::Passed,
            ActionPlanStepResultVerdict::Failed,
            ActionPlanStepResultVerdict::Skipped
        ]
    );
    assert_eq!(result.steps[1].code.as_deref(), Some(ActionPlanStepResultCode::CANCELLED));
    assert!(!result.steps[1].effect_uncertain);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn cancelled_while_the_last_step_ends_the_plan_says_cancelled_not_passed() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Continue", 0, Some(300), None)]);
    let result = fixture.run_through(&plan, &[100, 200, 300, 400], cancelling).await;

    assert_eq!(result.verdict, ActionPlanResultVerdict::Cancelled);
    assert_eq!(verdicts(&result), [ActionPlanStepResultVerdict::Passed]);
    fixture.runtime.shutdown().await;
}

// MARK: Secrets and effects

#[tokio::test]
async fn a_secret_never_reaches_a_steps_message_or_summary() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![wait_for("hunter2", 0)]);
    let result = fixture
        .stepping(
            &[50, 100, 150, 200],
            fixture.with_access(|access| {
                let (plan, clock) = (plan.clone(), fixture.clock.clone() as SharedClock);
                async move {
                    ActionPlanExecutor::new(Arc::new(access), clock)
                        .with_mask(SecretMask::new(["hunter2"]))
                        .run(&plan, &CancellationToken::new(), |_| async {})
                        .await
                }
            }),
        )
        .await;

    let message = result.steps[0].message.as_deref().unwrap();
    assert!(!message.contains("hunter2"));
    assert!(message.contains(SecretMask::PLACEHOLDER));
    fixture.runtime.shutdown().await;
}

fn plan_device(namespace: DeviceNamespace) -> DeviceDescriptor {
    let mut init = DeviceDescriptorInit::new(
        DeviceId::new(namespace, "plan").unwrap(),
        "Plan device",
        "Test",
        DeviceObservedState::Started,
        1,
    );
    init.boot_identity = Some("boot".to_owned());
    if namespace == DeviceNamespace::AndroidDevice {
        init.physical_connection = Some(
            PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "Example Phone", None, None)
                .unwrap(),
        );
    }
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn erasing_app_data_asks_only_on_a_physical_device_and_only_without_this_calls_confirmation() {
    let erase = ActionPlan::new(vec![
        ActionPlanStep::new(
            0,
            "erase_app",
            "erase_app",
            ActionPlanStepCall::Application(ActionPlanApplicationOperation::ClearData(None)),
        ),
        ActionPlanStep::new(
            1,
            "erase_app",
            "erase_app",
            ActionPlanStepCall::Application(ActionPlanApplicationOperation::Uninstall("com.example.other".to_owned())),
        ),
    ]);
    let input = ActionPlan::new(vec![tap("Continue", 0, None, None)]);
    let physical = plan_device(DeviceNamespace::AndroidDevice);

    for namespace in [DeviceNamespace::IosSimulator, DeviceNamespace::AndroidEmulator] {
        erase.require_erasure_confirmation(&plan_device(namespace), "batch", None).unwrap();
    }
    let error = erase
        .require_erasure_confirmation(&physical, "Scenario", Some("com.example.app"))
        .expect_err("A physical device asks before its data is erased.");
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("deviceId"), Some(physical.device_id.as_str()));
    assert!(error.message.contains("com.example.app, com.example.other"));
    SessionCallConfirmation::scope(true, async {
        erase.require_erasure_confirmation(&physical, "batch", None).unwrap();
    })
    .await;
    input.require_erasure_confirmation(&physical, "batch", None).unwrap();
    assert_eq!(erase.erased_applications(Some("com.example.app")), ["com.example.app", "com.example.other"]);
    let mut unnamed = vec![ActionPlan::SELECTED_APPLICATION.to_owned(), "com.example.other".to_owned()];
    unnamed.sort();
    assert_eq!(erase.erased_applications(None), unnamed);
}

#[tokio::test]
async fn a_long_step_taps_when_the_button_appears_after_seventy_seconds() {
    let fixture = fixture_with_button(false);
    let plan = ActionPlan::new(vec![tap("Continue", 0, Some(90_000), Some(InputCompletionPolicy::dispatch()))]);
    let clock = fixture.clock.clone();
    let advance = async move {
        clock.wait_for_sleep_until(100_000_000).await;
        clock.advance_to(70_000_000_000);
    };
    let run = fixture.run(&plan, &[70_100]);
    tokio::pin!(run);
    let (result, _) = tokio::select! {
        result = &mut run => result,
        () = advance => run.await,
    };
    assert_eq!(result.verdict, ActionPlanResultVerdict::Passed);
    assert_eq!(result.steps[0].duration_milliseconds, Some(70_100));
    assert_eq!(fixture.input_details(), ["element:tap"]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn cancelling_at_sixty_five_seconds_releases_the_session_without_waiting_for_ninety() {
    let fixture = fixture();
    let plan = ActionPlan::new(vec![tap("Missing", 0, Some(90_000), None)]);
    let token = CancellationToken::new();
    let cancel = async {
        fixture.clock.wait_for_sleep_until(100_000_000).await;
        fixture.clock.advance_to(65_000_000_000);
        fixture.clock.wait_for_sleep_until(65_100_000_000).await;
        token.cancel();
    };
    let run = fixture.run_through(&plan, &[], |access| (access, token.clone()));
    tokio::pin!(run);
    let result = tokio::select! {
        result = &mut run => result,
        () = cancel => run.await,
    };
    assert_eq!(result.verdict, ActionPlanResultVerdict::Cancelled);
    assert_eq!(result.steps[0].duration_milliseconds, Some(65_000));
    assert!(fixture.input_details().is_empty());
    fixture.with_access(|_| async {}).await;
    fixture.runtime.shutdown().await;
}
