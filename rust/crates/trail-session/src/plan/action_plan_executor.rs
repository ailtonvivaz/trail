//! Runs an action plan step by step, each call made the way its own tool makes it.

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;

use tokio_util::sync::CancellationToken;
use trail_application::ApplicationOperationReceipt;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementWaitCondition, ElementWaitOutcome, ElementWaitState,
    ElementWaitUntil, InputAction, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields,
    PerceptionSnapshot, SynchronizationMode, SynchronizationResult, SynchronizationSignal, SynchronizationTerminal,
    SynchronizationWaitRequest, TapHitTest, UndispatchedInput,
};

use super::action_plan::{
    ActionPlan, ActionPlanApplicationOperation, ActionPlanResult, ActionPlanResultVerdict, ActionPlanStep,
    ActionPlanStepCall, ActionPlanStepDetail, ActionPlanStepResult, ActionPlanStepResultCode,
    ActionPlanStepResultVerdict, ActionStepPerformer,
};
use super::secret_mask::SecretMask;

static LOG: Logger = Logger::new(Area::Runtime, "action-plan");

type WallClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

/// Runs an `ActionPlan` step by step through an `ActionStepPerformer`, which makes each call the
/// way that tool's own call makes it.
///
/// Rules, the same for an agent's batch and a Scenario:
/// - an element step first waits for its target to be `actionable` (a single call acts on the
///   screen it reads and does not wait; in a plan no agent looks between the steps), except a
///   reference (`@e3`), which names an element of the screen already shown and answers
///   `stale_ref` at once;
/// - an input step without `completion` waits for the screen to settle;
/// - the first failure stops the plan and the steps after it are `skipped`; an input whose effect
///   is uncertain is never sent again;
/// - cancellation (the caller's token) fails the current step as `cancelled` and skips the rest;
/// - secrets never leave in a message.
#[derive(Clone)]
pub struct ActionPlanExecutor {
    performer: Arc<dyn ActionStepPerformer>,
    mask: SecretMask,
    /// When the plan started and finished, as a person reads it.
    now: WallClock,
    /// How long each step took.
    clock: SharedClock,
}

/// Why a step failed.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Failure {
    code: String,
    message: String,
    effect_uncertain: bool,
}

impl Failure {
    fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), effect_uncertain: false }
    }
}

#[derive(Debug, Default)]
struct Outcome {
    failure: Option<Failure>,
    note: Option<String>,
    detail: Option<ActionPlanStepDetail>,
    /// The screen this step left, when it read one.
    synchronization: Option<SynchronizationResult>,
    /// The app in focus when the step read the screen before acting.
    application: Option<String>,
    /// The screen the step read to do its work, for the caller's evidence.
    screen: Option<Arc<PerceptionSnapshot>>,
}

impl Outcome {
    fn failed(failure: Failure) -> Self {
        Self { failure: Some(failure), ..Self::default() }
    }
}

#[derive(Debug, Default)]
struct Readiness {
    failure: Option<Failure>,
    /// The app the screen showed.
    application: Option<String>,
    /// The screen the wait last read.
    screen: Option<Arc<PerceptionSnapshot>>,
}

impl ActionPlanExecutor {
    pub const DEFAULT_TIMEOUT_MILLISECONDS: u64 = 10_000;

    /// `clock` times the steps; the plan's start and end are read from the system's wall clock
    /// (`with_now` replaces it).
    pub fn new(performer: Arc<dyn ActionStepPerformer>, clock: SharedClock) -> Self {
        Self { performer, mask: SecretMask::none(), now: Arc::new(SystemTime::now), clock }
    }

    pub fn with_mask(mut self, mask: SecretMask) -> Self {
        self.mask = mask;
        self
    }

    pub fn with_now(mut self, now: impl Fn() -> SystemTime + Send + Sync + 'static) -> Self {
        self.now = Arc::new(now);
        self
    }

    fn uptime_milliseconds(&self) -> u64 {
        self.clock.now() / 1_000_000
    }

    /// The plan as it starts: every step `pending`.
    pub fn initial_result(&self, plan: &ActionPlan) -> ActionPlanResult {
        ActionPlanResult {
            verdict: ActionPlanResultVerdict::Running,
            started_at: (self.now)(),
            finished_at: None,
            stopped_at: None,
            steps: plan
                .steps
                .iter()
                .map(|step| ActionPlanStepResult {
                    index: step.index,
                    tool: step.tool.clone(),
                    title: step.title.clone(),
                    summary: self.mask.apply(&step.summary),
                    verdict: ActionPlanStepResultVerdict::Pending,
                    code: None,
                    message: None,
                    duration_milliseconds: None,
                    effect_uncertain: false,
                    note: None,
                    detail: None,
                    screen: None,
                })
                .collect(),
            synchronization: None,
        }
    }

    /// Runs every step. `observe` gets the result after every change, awaited before the next step
    /// starts (a Scenario captures its evidence there). Never fails: every problem is a step's
    /// verdict. `cancelled` stops the plan: the step running fails as `cancelled` and the rest are
    /// skipped.
    pub async fn run<F, Fut>(
        &self,
        plan: &ActionPlan,
        cancelled: &CancellationToken,
        mut observe: F,
    ) -> ActionPlanResult
    where
        F: FnMut(ActionPlanResult) -> Fut + Send,
        Fut: Future<Output = ()> + Send,
    {
        let mut result = self.initial_result(plan);
        observe(result.clone()).await;
        // The app the last read screen showed: a step that names none settles on it.
        let mut application: Option<String> = None;
        for (position, step) in plan.steps.iter().enumerate() {
            if cancelled.is_cancelled() {
                self.fail(&mut result, position, ActionPlanStepResultCode::CANCELLED, "The plan was cancelled.");
                break;
            }
            result.steps[position].verdict = ActionPlanStepResultVerdict::Running;
            observe(result.clone()).await;
            let started = self.uptime_milliseconds();
            let sent = AtomicBool::new(false);
            let outcome = tokio::select! {
                biased;
                // A step that already finished keeps its answer.
                outcome = self.execute(step, application.as_deref(), &sent) => outcome,
                () = cancelled.cancelled() => Outcome::failed(Self::cancelled(sent.load(Ordering::Acquire), step)),
            };
            application = outcome
                .synchronization
                .as_ref()
                .and_then(SynchronizationResult::snapshot_after_settling)
                .map(|snapshot| snapshot.application_id.clone())
                .or(outcome.application)
                .or(application);
            let step_result = &mut result.steps[position];
            step_result.duration_milliseconds = Some(self.uptime_milliseconds().wrapping_sub(started));
            step_result.detail = outcome.detail;
            step_result.screen = outcome.screen;
            if let Some(synchronization) = outcome.synchronization {
                result.synchronization = Some(synchronization);
            }
            match outcome.failure {
                Some(failure) => {
                    result.steps[position].effect_uncertain = failure.effect_uncertain;
                    self.fail(&mut result, position, &failure.code, &failure.message);
                    LOG.info(
                        "Plan step failed",
                        &[
                            ("step", LogValue::public(position)),
                            ("code", LogValue::id(&failure.code)),
                            ("message", LogValue::private(self.mask.apply(&failure.message))),
                        ],
                    );
                }
                None => {
                    let step_result = &mut result.steps[position];
                    step_result.verdict = ActionPlanStepResultVerdict::Passed;
                    step_result.note = outcome.note.map(|note| self.mask.apply(&note));
                }
            }
            observe(result.clone()).await;
            if result.verdict != ActionPlanResultVerdict::Running {
                break;
            }
        }
        // Cancelled while the last step read its screen: every step ran, but the caller stopped the
        // plan.
        if result.verdict == ActionPlanResultVerdict::Running {
            result.verdict = if cancelled.is_cancelled() {
                ActionPlanResultVerdict::Cancelled
            } else {
                ActionPlanResultVerdict::Passed
            };
        }
        if result.synchronization.as_ref().and_then(SynchronizationResult::snapshot_after_settling).is_none()
            && result.verdict != ActionPlanResultVerdict::Cancelled
        {
            let screen = tokio::select! {
                biased;
                screen = self.final_screen() => screen,
                () = cancelled.cancelled() => None,
            };
            if let Some(screen) = screen {
                result.synchronization = Some(screen);
            }
        }
        result.finished_at = Some((self.now)());
        observe(result.clone()).await;
        result
    }

    // MARK: Steps

    /// `application`: the app the last read screen showed, for a step that names none. `sent`
    /// turns true as the step's input leaves for the device.
    async fn execute(&self, step: &ActionPlanStep, application: Option<&str>, sent: &AtomicBool) -> Outcome {
        let timeout = step.timeout_milliseconds.unwrap_or(Self::DEFAULT_TIMEOUT_MILLISECONDS);
        match self.execute_call(step, application, timeout, sent).await {
            Ok(outcome) => outcome,
            Err(error) if error.code == TrailErrorCode::Cancelled => {
                Outcome::failed(Self::cancelled(sent.load(Ordering::Acquire), step))
            }
            Err(error) => Outcome::failed(Failure {
                code: error.code.as_str().to_owned(),
                message: error.message.clone(),
                effect_uncertain: sent.load(Ordering::Acquire) && Self::is_uncertain(error.code),
            }),
        }
    }

    async fn execute_call(
        &self,
        step: &ActionPlanStep,
        application: Option<&str>,
        timeout: u64,
        sent: &AtomicBool,
    ) -> TrailResult<Outcome> {
        match &step.call {
            ActionPlanStepCall::Input { action, completion, scroll_into_view, expect_screen_reader } => {
                let deadline = self.clock.now().saturating_add(timeout.saturating_mul(1_000_000));
                let waits = matches!(action, InputAction::Element(element)
                    if !scroll_into_view && element.query().stable_id.is_none());
                // The attempt that sent nothing, and the screen it could not ground on.
                let mut undispatched: Option<(TrailError, Option<Arc<PerceptionSnapshot>>)> = None;
                let mut retried = false;
                let (receipt, screen) = loop {
                    let mut focused = application.map(str::to_owned);
                    let mut screen = None;
                    // A reference (`@e3`) names one element of the screen the caller was shown: it
                    // does not come back by waiting, and the action itself answers `stale_ref` at once.
                    if let InputAction::Element(element) = action
                        && waits
                    {
                        // The first wait gets the step's whole timeout; another, what is left of it.
                        let left = match &undispatched {
                            None => timeout,
                            Some(_) => deadline.saturating_sub(self.clock.now()).div_ceil(1_000_000).max(1),
                        };
                        let actionable = self.await_actionable(element, left).await?;
                        if let Some(failure) = actionable.failure {
                            // A step that already tried fails with what stopped that attempt.
                            return match undispatched {
                                Some((error, _)) => Err(error),
                                None => Ok(Outcome::failed(failure)),
                            };
                        }
                        // Trying again on the screen that already failed fails the same way: only a
                        // screen that changed since (a list closing, the next field mounting) can
                        // ground now.
                        if let Some((error, failed_on)) = undispatched.take() {
                            // A screen over the app does not show in the reading: the wait that just
                            // ended saw it leave.
                            let unchanged = !TapHitTest::stopped_under_screen(&error)
                                && match (&failed_on, &actionable.screen) {
                                    (Some(failed), Some(now)) => failed.elements == now.elements,
                                    _ => true,
                                };
                            if unchanged {
                                return Err(error);
                            }
                        }
                        focused = actionable.application.or(focused);
                        screen = actionable.screen;
                    }
                    let policy = match completion {
                        Some(completion) => completion.clone(),
                        None => Self::settled_policy_for(action, focused.as_deref(), timeout)?,
                    };
                    let request = InputActionRequest::new(
                        uuid::Uuid::new_v4().to_string(),
                        action.clone(),
                        policy,
                        *scroll_into_view,
                        *expect_screen_reader,
                        false,
                    )?
                    // The wait just read the target actionable: the action grounds on that reading.
                    .deciding_on(screen.clone())
                    .retrying(retried)
                    .until(deadline);
                    sent.store(true, Ordering::Release);
                    match self.performer.perform_input(request).await {
                        Ok(receipt) => break (receipt, screen),
                        // The screen the wait read was still changing and the action could not find
                        // its target on it. Nothing reached the device, so with time left the step
                        // waits for its target again and retries on a screen that changed.
                        Err(error) if waits && UndispatchedInput::marks(&error) && self.clock.now() < deadline => {
                            sent.store(false, Ordering::Release);
                            LOG.debug(
                                "Plan step grounds again",
                                &[("error.code", LogValue::public(error.code.as_str()))],
                            );
                            retried = true;
                            undispatched = Some((error, screen));
                        }
                        Err(error) => return Err(error),
                    }
                };
                let synchronization = receipt.synchronization.as_deref().cloned();
                // The screen the step waited on before acting; else the one it settled on.
                let screen = screen.or_else(|| {
                    synchronization.as_ref().and_then(SynchronizationResult::shared_snapshot_after_settling)
                });
                Ok(Outcome {
                    screen,
                    note: Self::settle_note(synchronization.as_ref(), timeout),
                    detail: Some(ActionPlanStepDetail::Input(receipt)),
                    synchronization,
                    ..Outcome::default()
                })
            }
            ActionPlanStepCall::Wait(request) => {
                let result = self.performer.wait_for_synchronization(request).await?;
                Ok(Self::verdict(result, request, ActionPlanStepResultCode::SYNC_TIMEOUT))
            }
            ActionPlanStepCall::AssertElement(request) => {
                let result = self.performer.wait_for_synchronization(request).await?;
                Ok(Self::verdict(result, request, ActionPlanStepResultCode::ASSERTION_FAILED))
            }
            ActionPlanStepCall::Scroll(request) => {
                sent.store(true, Ordering::Release);
                let result = self.performer.scroll(request.clone()).await?;
                let failure = request.until.as_ref().and_then(|until| match &result.element {
                    Some(element) if !element.satisfied => Some(Failure::new(
                        Self::code_for(element.state),
                        format!(
                            "Scrolled {} without finding {}: {}.",
                            result.outcome.direction.as_str(),
                            until.query.summary(),
                            Self::explain(element)
                        ),
                    )),
                    Some(_) => None,
                    None => Some(Failure::new(
                        TrailErrorCode::TargetNotFound.as_str(),
                        format!(
                            "Scrolled {} without a completed read of {}.",
                            result.outcome.direction.as_str(),
                            until.query.summary()
                        ),
                    )),
                });
                let screen = result.terminal_snapshot.clone();
                Ok(Outcome {
                    failure,
                    screen,
                    detail: Some(ActionPlanStepDetail::Scroll(result)),
                    ..Outcome::default()
                })
            }
            ActionPlanStepCall::Notification(operation) => {
                sent.store(true, Ordering::Release);
                let allowed = self.performer.perform_notification(operation).await?;
                let note = (allowed == Some(false)).then(|| "Notifications are off for the app.".to_owned());
                Ok(Outcome { note, ..Outcome::default() })
            }
            ActionPlanStepCall::Application(operation) => {
                sent.store(true, Ordering::Release);
                let receipt = self.performer.perform_application_operation(operation).await?;
                let (settled, note) = self.settle_after(operation, &receipt, timeout).await;
                Ok(Outcome {
                    screen: settled.as_ref().and_then(SynchronizationResult::shared_snapshot_after_settling),
                    note,
                    detail: Some(ActionPlanStepDetail::Application { receipt, settled: settled.clone() }),
                    synchronization: settled,
                    ..Outcome::default()
                })
            }
        }
    }

    async fn await_actionable(&self, element: &ElementInputAction, timeout: u64) -> TrailResult<Readiness> {
        let result = self.wait_for(element, timeout).await?;
        if let Some(failure) = Self::unmet(&result, element, timeout) {
            return Ok(Readiness { failure: Some(failure), application: None, screen: None });
        }
        Ok(Readiness {
            failure: None,
            application: result.snapshot_after_settling().map(|snapshot| snapshot.application_id.clone()),
            screen: result.shared_snapshot_after_settling(),
        })
    }

    async fn wait_for(&self, element: &ElementInputAction, timeout: u64) -> TrailResult<SynchronizationResult> {
        let request = Self::element_wait(
            ElementWaitCondition::new(element.query().clone(), ElementWaitUntil::Actionable, None)?,
            element.application(),
            timeout,
        )?;
        self.performer.wait_for_synchronization(&request).await
    }

    /// Why the target was not actionable within the step's `timeout`; `None` when it was.
    fn unmet(result: &SynchronizationResult, element: &ElementInputAction, timeout: u64) -> Option<Failure> {
        if result.terminal == SynchronizationTerminal::Satisfied {
            return None;
        }
        if let Some(failure) = Self::runtime_failure(result) {
            return Some(failure);
        }
        let explanation = result.element.as_ref().map_or_else(|| "no read completed".to_owned(), Self::explain);
        let code = match &result.element {
            Some(outcome) => Self::code_for(outcome.state).to_owned(),
            None => result.failure_code.unwrap_or(TrailErrorCode::TargetNotFound).as_str().to_owned(),
        };
        Some(Failure::new(
            code,
            format!("{} was not actionable after {timeout} ms: {explanation}.", element.query().summary()),
        ))
    }

    /// The settled wait after an application operation: semantic on the launched app, else
    /// visual. The operation already ran, so a wait that cannot read the screen is a note, never a
    /// failure.
    async fn settle_after(
        &self,
        operation: &ActionPlanApplicationOperation,
        receipt: &ApplicationOperationReceipt,
        timeout: u64,
    ) -> (Option<SynchronizationResult>, Option<String>) {
        let application = match operation {
            ActionPlanApplicationOperation::Launch(..) | ActionPlanApplicationOperation::Activate(_) => {
                receipt.application_id.clone()
            }
            _ => None,
        };
        let settled = async {
            let request = SynchronizationWaitRequest::new(
                application.clone(),
                Self::settled_policy(application.as_deref(), timeout)?,
                None,
                None,
                None,
            )?;
            self.performer.wait_for_synchronization(&request).await
        };
        match settled.await {
            Ok(result) => {
                let note = Self::settle_note(Some(&result), timeout);
                (Some(result), note)
            }
            Err(error) => {
                LOG.debug("Settle after an application step failed", &[("error", LogValue::error(&error))]);
                (
                    None,
                    Some(format!(
                        "The step ran; the screen after it could not be read: {}",
                        self.mask.apply(&error.message)
                    )),
                )
            }
        }
    }

    /// The screen when the last step that ran did not read it (a scroll, a failure before
    /// reading).
    async fn final_screen(&self) -> Option<SynchronizationResult> {
        let screen = async {
            let request = SynchronizationWaitRequest::new(None, Self::settled_policy(None, 3_000)?, None, None, None)?;
            self.performer.wait_for_synchronization(&request).await
        };
        match screen.await {
            Ok(result) => Some(result),
            Err(error) => {
                LOG.debug("Final screen of the plan not read", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    // MARK: Verdicts

    fn verdict(result: SynchronizationResult, request: &SynchronizationWaitRequest, unmet_code: &str) -> Outcome {
        // An element wait is met when its condition held; a screen wait when the screen settled or
        // changed.
        let met = match request.element {
            None => matches!(result.terminal, SynchronizationTerminal::Settled | SynchronizationTerminal::Changed),
            Some(_) => result.terminal == SynchronizationTerminal::Satisfied,
        };
        let failure = if met {
            None
        } else if let Some(failure) = Self::runtime_failure(&result) {
            Some(failure)
        } else {
            let timeout = request.policy.timeout_milliseconds;
            Some(match &request.element {
                Some(condition) => {
                    let expectation = match condition.until {
                        ElementWaitUntil::Appears => "to appear".to_owned(),
                        ElementWaitUntil::Disappears => "to disappear".to_owned(),
                        ElementWaitUntil::Actionable => "to be actionable".to_owned(),
                        ElementWaitUntil::HasText => format!("to show \"{}\"", condition.text.as_deref().unwrap_or("")),
                    };
                    let explanation =
                        result.element.as_ref().map_or_else(|| "no read completed".to_owned(), Self::explain);
                    Failure::new(
                        unmet_code,
                        format!(
                            "Expected {} {expectation} within {timeout} ms: {explanation}.",
                            condition.query.summary()
                        ),
                    )
                }
                None => Failure::new(unmet_code, format!("The screen did not settle within {timeout} ms.")),
            })
        };
        Outcome {
            failure,
            screen: result.shared_snapshot_after_settling(),
            detail: Some(ActionPlanStepDetail::Synchronization(result.clone())),
            synchronization: Some(result),
            ..Outcome::default()
        }
    }

    fn fail(&self, result: &mut ActionPlanResult, position: usize, code: &str, message: &str) {
        let step = &mut result.steps[position];
        step.verdict = ActionPlanStepResultVerdict::Failed;
        step.code = Some(code.to_owned());
        step.message = Some(self.mask.apply(message));
        result.verdict = if code == ActionPlanStepResultCode::CANCELLED {
            ActionPlanResultVerdict::Cancelled
        } else {
            ActionPlanResultVerdict::Failed
        };
        result.stopped_at = Some(position);
        for later in result.steps.iter_mut().skip(position + 1) {
            if later.verdict == ActionPlanStepResultVerdict::Pending {
                later.verdict = ActionPlanStepResultVerdict::Skipped;
            }
        }
    }

    fn cancelled(sent: bool, step: &ActionPlanStep) -> Failure {
        let input = match step.call {
            ActionPlanStepCall::Input { .. }
            | ActionPlanStepCall::Scroll(_)
            | ActionPlanStepCall::Notification(_)
            | ActionPlanStepCall::Application(_) => true,
            ActionPlanStepCall::Wait(_) | ActionPlanStepCall::AssertElement(_) => false,
        };
        Failure {
            code: ActionPlanStepResultCode::CANCELLED.to_owned(),
            message: "The plan was cancelled.".to_owned(),
            effect_uncertain: sent && input,
        }
    }

    /// An error after the input left: the device may have it.
    fn is_uncertain(code: TrailErrorCode) -> bool {
        matches!(
            code,
            TrailErrorCode::ActionOutcomeUnknown
                | TrailErrorCode::SessionStale
                | TrailErrorCode::Timeout
                | TrailErrorCode::ApplicationCrashed
                | TrailErrorCode::ApplicationNotResponding
                | TrailErrorCode::RunnerUnavailable
        )
    }

    // MARK: Policies

    /// The default completion of an input step: settled on an app's accessibility tree (the one
    /// the step names, else the one in focus when the screen was last read), else on the screen
    /// image. The image never settles while a text cursor blinks, so the tree is preferred
    /// whenever an app is known.
    fn settled_policy_for(
        action: &InputAction,
        focused: Option<&str>,
        timeout: u64,
    ) -> TrailResult<InputCompletionPolicy> {
        let mut application = focused;
        if let InputAction::Element(element) = action
            && let ApplicationTarget::Identifier(identifier) = element.application()
        {
            application = Some(identifier);
        }
        Self::settled_policy(application, timeout)
    }

    fn settled_policy(application: Option<&str>, timeout: u64) -> TrailResult<InputCompletionPolicy> {
        let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Settled);
        fields.signal =
            Some(if application.is_none() { SynchronizationSignal::Visual } else { SynchronizationSignal::Semantic });
        fields.application_id = application.map(str::to_owned);
        fields.timeout_milliseconds = Some(timeout);
        fields.poll_interval_milliseconds = Some(timeout.min(100));
        fields.quiet_window_milliseconds = Some(timeout.min(300));
        InputCompletionPolicy::for_step(fields)
    }

    fn element_wait(
        condition: ElementWaitCondition,
        application: &ApplicationTarget,
        timeout: u64,
    ) -> TrailResult<SynchronizationWaitRequest> {
        let application_id = match application {
            ApplicationTarget::Identifier(identifier) => Some(identifier.clone()),
            ApplicationTarget::Foreground => None,
        };
        let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Element);
        fields.application_id = application_id.clone();
        fields.timeout_milliseconds = Some(timeout);
        fields.poll_interval_milliseconds = Some(timeout.min(100));
        fields.quiet_window_milliseconds = Some(timeout.min(300));
        SynchronizationWaitRequest::new(
            application_id,
            InputCompletionPolicy::for_step(fields)?,
            None,
            None,
            Some(condition),
        )
    }

    fn settle_note(result: Option<&SynchronizationResult>, timeout: u64) -> Option<String> {
        let result = result?;
        match result.terminal {
            SynchronizationTerminal::TimedOut => Some(format!("The screen did not settle within {timeout} ms.")),
            SynchronizationTerminal::Failed => Some(format!(
                "The step ran; the screen after it could not be read ({}).",
                result.failure_code.unwrap_or(TrailErrorCode::Internal).as_str()
            )),
            _ => None,
        }
    }

    /// The wait could not read the screen (app gone, Session lost): a runtime failure with its own
    /// code, never an unmet condition.
    fn runtime_failure(result: &SynchronizationResult) -> Option<Failure> {
        // A timeout can retain an older sighting when the last read failed.
        let unreadable = result.mode == SynchronizationMode::Element
            && result.terminal == SynchronizationTerminal::TimedOut
            && (result.element.is_none() || result.failure_code.is_some());
        if result.terminal != SynchronizationTerminal::Failed && !unreadable {
            return None;
        }
        let code =
            result.failure_code.unwrap_or(if unreadable { TrailErrorCode::Timeout } else { TrailErrorCode::Internal });
        Some(Failure::new(code.as_str(), format!("The wait could not read the screen ({}).", code.as_str())))
    }

    fn code_for(state: ElementWaitState) -> &'static str {
        match state {
            ElementWaitState::NotFound | ElementWaitState::Offscreen => TrailErrorCode::TargetNotFound.as_str(),
            ElementWaitState::Ambiguous => TrailErrorCode::TargetAmbiguous.as_str(),
            ElementWaitState::SystemOverlay => TrailErrorCode::SystemOverlayPresent.as_str(),
            ElementWaitState::Disabled
            | ElementWaitState::Moving
            | ElementWaitState::Covered
            | ElementWaitState::TextMismatch
            | ElementWaitState::Present
            | ElementWaitState::Actionable => TrailErrorCode::TargetNotActionable.as_str(),
        }
    }

    /// Why an element never qualified, from the wait's last read.
    fn explain(outcome: &ElementWaitOutcome) -> String {
        let mut text = format!("last seen {}", outcome.state.as_str());
        if outcome.candidate_count > 1 {
            text.push_str(&format!(", {} candidates", outcome.candidate_count));
        }
        if let Some(covered_by) = &outcome.covered_by {
            text.push_str(&format!(", covered by {covered_by}"));
        }
        if let Some(system_owner) = &outcome.system_owner {
            text.push_str(&format!(", system surface {system_owner} on top"));
        }
        text
    }
}

#[cfg(test)]
mod tests {
    use trail_runtime::{ElementQuery, ElementQueryFields, PhysicalInputAction, SynchronizationTiming};

    use super::*;

    const APPLICATION_ID: &str = "com.example.app";

    fn element_wait(value: &str) -> SynchronizationWaitRequest {
        let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Element);
        fields.application_id = Some(APPLICATION_ID.to_owned());
        fields.timeout_milliseconds = Some(200);
        fields.poll_interval_milliseconds = Some(50);
        fields.quiet_window_milliseconds = Some(100);
        let query =
            ElementQuery::new(ElementQueryFields { value: Some(value.to_owned()), ..ElementQueryFields::default() })
                .unwrap();
        SynchronizationWaitRequest::new(
            Some(APPLICATION_ID.to_owned()),
            InputCompletionPolicy::new(fields).unwrap(),
            None,
            None,
            Some(ElementWaitCondition::new(query, ElementWaitUntil::Appears, None).unwrap()),
        )
        .unwrap()
    }

    /// An assertion reports the read failure even after an earlier miss.
    fn unreadable_assertion(cause: Option<TrailErrorCode>, earlier_miss: bool, expected: TrailErrorCode) {
        let timing = SynchronizationTiming {
            first_change_nanoseconds: None,
            settle_nanoseconds: None,
            total_nanoseconds: 200_000_000,
        };
        let mut unreadable =
            SynchronizationResult::new(SynchronizationMode::Element, SynchronizationTerminal::TimedOut, timing);
        unreadable.observation_count = usize::from(earlier_miss);
        unreadable.failure_code = cause;
        unreadable.element = earlier_miss.then_some(ElementWaitOutcome {
            until: ElementWaitUntil::Appears,
            satisfied: false,
            state: ElementWaitState::NotFound,
            matched_by: None,
            text_matched_by: None,
            candidate_count: 0,
            element: None,
            covered_by: None,
            system_owner: None,
        });
        let outcome = ActionPlanExecutor::verdict(
            unreadable,
            &element_wait("Continue"),
            ActionPlanStepResultCode::ASSERTION_FAILED,
        );
        assert_eq!(
            outcome.failure,
            Some(Failure::new(
                expected.as_str(),
                format!("The wait could not read the screen ({}).", expected.as_str())
            ))
        );
    }

    #[test]
    fn an_assertion_that_never_read_the_screen_reports_a_timeout() {
        unreadable_assertion(None, false, TrailErrorCode::Timeout);
    }

    #[test]
    fn an_assertion_reports_the_read_failure_it_met() {
        unreadable_assertion(Some(TrailErrorCode::CapabilityUnavailable), false, TrailErrorCode::CapabilityUnavailable);
    }

    #[test]
    fn an_assertion_reports_the_read_failure_even_after_an_earlier_miss() {
        unreadable_assertion(Some(TrailErrorCode::RunnerUnavailable), true, TrailErrorCode::RunnerUnavailable);
    }

    #[test]
    fn a_step_that_names_no_app_settles_on_the_app_last_seen_in_focus_and_on_the_image_when_none_was() {
        let typing = InputAction::Physical(PhysicalInputAction::TypeFocused { text: "Ada".to_owned() });

        let focused = ActionPlanExecutor::settled_policy_for(&typing, Some(APPLICATION_ID), 5_000).unwrap();
        let unknown = ActionPlanExecutor::settled_policy_for(&typing, None, 5_000).unwrap();

        assert_eq!(focused.signal, SynchronizationSignal::Semantic);
        assert_eq!(focused.application_id.as_deref(), Some(APPLICATION_ID));
        assert_eq!(unknown.signal, SynchronizationSignal::Visual);
        assert_eq!(unknown.application_id, None);
    }

    #[test]
    fn losing_the_devices_helper_after_an_input_left_counts_as_an_uncertain_effect() {
        assert!(ActionPlanExecutor::is_uncertain(TrailErrorCode::RunnerUnavailable));
        assert!(!ActionPlanExecutor::is_uncertain(TrailErrorCode::TargetNotFound));
    }
}
