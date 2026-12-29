use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_application::ApplicationOperationReceipt;
use trail_base::{ContinuousRuntimeClock, DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonActionBatchController;
use trail_runtime::{
    ActionReceipt, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, ScrollRequest, ScrollResult,
    SessionCallConfirmation, SynchronizationMode, SynchronizationResult, SynchronizationWaitRequest,
};
use trail_session::{
    ActionPlan, ActionPlanApplicationOperation, ActionPlanResultVerdict, ActionPlanStep, ActionPlanStepCall,
    ActionPlanStepResultVerdict, ActionStepPerformer, SecretMask,
};

/// A device that refuses every operation; a stuck one never answers a wait until the wait is
/// cancelled.
struct Performer {
    stuck: bool,
}

fn refused() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Cancelled.")
}

#[async_trait]
impl ActionStepPerformer for Performer {
    async fn perform_input(&self, _: InputActionRequest) -> TrailResult<ActionReceipt> {
        Err(refused())
    }

    async fn wait_for_synchronization(&self, _: &SynchronizationWaitRequest) -> TrailResult<SynchronizationResult> {
        if self.stuck {
            std::future::pending::<()>().await;
        }
        Err(refused())
    }

    async fn scroll(&self, _: ScrollRequest) -> TrailResult<ScrollResult> {
        Err(refused())
    }

    async fn perform_notification(&self, _: &trail_application::NotificationOperation) -> TrailResult<Option<bool>> {
        panic!("unexpected notification operation")
    }

    async fn perform_application_operation(
        &self,
        _: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        Err(refused())
    }
}

fn wait_for_settled(index: usize) -> ActionPlanStep {
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Settled);
    fields.application_id = Some("com.example.app".to_owned());
    fields.timeout_milliseconds = Some(60_000);
    let policy = InputCompletionPolicy::new(fields).unwrap();
    let request =
        SynchronizationWaitRequest::new(Some("com.example.app".to_owned()), policy, None, None, None).unwrap();
    ActionPlanStep::new(index, "wait_for_settled", "wait_for_settled", ActionPlanStepCall::Wait(request))
}

#[tokio::test]
async fn a_batch_past_its_budget_fails_at_the_step_it_was_on_with_a_timeout() {
    let controller = DaemonActionBatchController::with(
        Duration::from_millis(50),
        Arc::new(ContinuousRuntimeClock),
        std::time::SystemTime::now,
    );
    let device = DeviceId::parse("ios-simulator:budget").unwrap();
    let plan = ActionPlan::new(vec![wait_for_settled(0), wait_for_settled(1)]);

    let run = controller.run(
        "00000000-0000-4000-8000-000000000001",
        &device,
        plan,
        SecretMask::default(),
        Arc::new(Performer { stuck: true }),
    );
    let result = tokio::time::timeout(Duration::from_secs(30), run).await.unwrap().unwrap();

    assert_eq!(result.verdict, ActionPlanResultVerdict::Failed);
    let verdicts: Vec<_> = result.steps.iter().map(|step| step.verdict).collect();
    assert_eq!(verdicts, [ActionPlanStepResultVerdict::Failed, ActionPlanStepResultVerdict::Skipped]);
    assert_eq!(result.steps[0].code.as_deref(), Some(TrailErrorCode::Timeout.as_str()));
    assert_eq!(
        result.steps[0].message.as_deref(),
        Some("The batch ran longer than 0.05 s, so it stopped here; split it into shorter batches.")
    );
}

#[tokio::test]
async fn only_running_batches_block_replacement() {
    let controller = DaemonActionBatchController::new(Arc::new(ContinuousRuntimeClock));
    let batch = "00000000-0000-4000-8000-000000000003";
    let device = DeviceId::parse("ios-simulator:budget").unwrap();
    let mut work = Box::pin(controller.run(
        batch,
        &device,
        ActionPlan::new(vec![wait_for_settled(0)]),
        SecretMask::default(),
        Arc::new(Performer { stuck: true }),
    ));
    assert!(futures_util::poll!(&mut work).is_pending());
    assert!(controller.has_running_batches());
    controller.cancel(batch).await.unwrap();
    work.await.unwrap();
    assert!(!controller.has_running_batches());
    assert!(controller.read(batch).is_ok());
}

#[tokio::test]
async fn an_id_that_never_ran_is_not_found_and_a_finished_batch_cancels_to_its_result() {
    let controller = DaemonActionBatchController::new(Arc::new(ContinuousRuntimeClock));
    let unknown = controller.read("00000000-0000-4000-8000-000000000009").unwrap_err();
    assert_eq!(unknown.code, TrailErrorCode::InvalidArgument);
    let batch = "00000000-0000-4000-8000-000000000002";
    let device = DeviceId::parse("ios-simulator:budget").unwrap();
    let run = controller.run(
        batch,
        &device,
        ActionPlan::new(Vec::new()),
        SecretMask::default(),
        Arc::new(Performer { stuck: false }),
    );
    let result = run.await.unwrap();

    let entry = controller.cancel(batch).await.unwrap();

    assert_eq!(result.verdict, ActionPlanResultVerdict::Passed);
    assert_eq!(entry.result.verdict, ActionPlanResultVerdict::Passed);
}

/// Records whether the person's confirmation reached the step.
#[derive(Default)]
struct Confirmation(std::sync::Mutex<Vec<bool>>);

#[async_trait]
impl ActionStepPerformer for Confirmation {
    async fn perform_input(&self, _: InputActionRequest) -> TrailResult<ActionReceipt> {
        Err(refused())
    }

    async fn wait_for_synchronization(&self, _: &SynchronizationWaitRequest) -> TrailResult<SynchronizationResult> {
        Err(refused())
    }

    async fn scroll(&self, _: ScrollRequest) -> TrailResult<ScrollResult> {
        Err(refused())
    }

    async fn perform_notification(&self, _: &trail_application::NotificationOperation) -> TrailResult<Option<bool>> {
        panic!("unexpected notification operation")
    }

    async fn perform_application_operation(
        &self,
        _: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        self.0.lock().unwrap().push(SessionCallConfirmation::is_confirmed());
        Err(refused())
    }
}

#[tokio::test]
async fn the_confirmation_of_the_call_reaches_its_steps() {
    let device = DeviceId::parse("ios-simulator:daemon-batch-device").unwrap();
    let controller = DaemonActionBatchController::new(ContinuousRuntimeClock::shared());
    let performer = Arc::new(Confirmation::default());
    for (batch, confirmed) in [("confirmed", true), ("unconfirmed", false)] {
        let step = ActionPlanStep::new(
            0,
            "activate_app",
            "activate_app",
            ActionPlanStepCall::Application(ActionPlanApplicationOperation::Activate(None)),
        );
        SessionCallConfirmation::scope(
            confirmed,
            controller.run(batch, &device, ActionPlan::new(vec![step]), SecretMask::default(), performer.clone()),
        )
        .await
        .unwrap();
    }
    assert_eq!(*performer.0.lock().unwrap(), [true, false]);
}
