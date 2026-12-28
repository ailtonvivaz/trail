//! The action batches of this daemon: at most one running per device, each answered when its last
//! step ends. Finished batches stay readable by id for a while, in memory only: the last
//! `RETAINED_PER_DEVICE` of each device, for `RETENTION`.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionCallConfirmation;
use trail_session::{
    ActionPlan, ActionPlanExecutor, ActionPlanResult, ActionPlanResultVerdict, ActionPlanStepResultCode,
    ActionPlanStepResultVerdict, ActionStepPerformer, SecretMask,
};

static LOG: Logger = Logger::new(Area::Daemon, "action-batch");

type Running = Shared<BoxFuture<'static, ActionPlanResult>>;
type Now = Arc<dyn Fn() -> SystemTime + Send + Sync>;

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonActionBatchEntry {
    pub device_id: DeviceId,
    pub result: ActionPlanResult,
    pub finished_at: Option<SystemTime>,
}

#[derive(Default)]
struct State {
    entries: HashMap<String, DaemonActionBatchEntry>,
    tasks: HashMap<String, (CancellationToken, Running)>,
    running_by_device: HashMap<DeviceId, String>,
    closed: bool,
    over_budget: HashSet<String>,
}

struct Inner {
    budget: Duration,
    clock: SharedClock,
    now: Now,
    state: Mutex<State>,
}

pub struct DaemonActionBatchController {
    inner: Arc<Inner>,
}

impl DaemonActionBatchController {
    pub const RETAINED_PER_DEVICE: usize = 20;
    pub const RETENTION: Duration = Duration::from_secs(60 * 60);
    /// The longest a batch runs. It stays under the clients' 300 s request budget, so a caller
    /// always gets the answer instead of a transport timeout while the device goes on.
    pub const DEFAULT_BUDGET: Duration = Duration::from_secs(240);

    pub fn new(clock: SharedClock) -> Self {
        Self::with(Self::DEFAULT_BUDGET, clock, SystemTime::now)
    }

    pub fn with(budget: Duration, clock: SharedClock, now: impl Fn() -> SystemTime + Send + Sync + 'static) -> Self {
        Self { inner: Arc::new(Inner { budget, clock, now: Arc::new(now), state: Mutex::default() }) }
    }

    /// Runs a checked plan and answers with its result. Dropping the returned future cancels the
    /// batch, as the cancellation route does.
    pub async fn run(
        &self,
        batch_id: &str,
        device_id: &DeviceId,
        plan: ActionPlan,
        mask: SecretMask,
        performer: Arc<dyn ActionStepPerformer>,
    ) -> TrailResult<ActionPlanResult> {
        let inner = &self.inner;
        let cancelled = CancellationToken::new();
        let running = {
            let mut state = inner.state();
            if state.closed {
                return Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down."));
            }
            if state.entries.contains_key(batch_id) {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "A batch with this id already ran; send a new batchId.",
                )
                .detail("batchId", batch_id));
            }
            if state.running_by_device.contains_key(device_id) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "A batch is already running on this device.",
                )
                .detail("deviceId", device_id.as_str()));
            }
            let now = inner.now.clone();
            let executor =
                ActionPlanExecutor::new(performer, inner.clock.clone()).with_mask(mask).with_now(move || now());
            inner.prune(&mut state);
            state.running_by_device.insert(device_id.clone(), batch_id.to_owned());
            state.entries.insert(
                batch_id.to_owned(),
                DaemonActionBatchEntry {
                    device_id: device_id.clone(),
                    result: executor.initial_result(&plan),
                    finished_at: None,
                },
            );
            LOG.info(
                "Action batch started",
                &[
                    ("batch", LogValue::id(batch_id)),
                    ("device", LogValue::id(device_id)),
                    ("steps", LogValue::public(plan.steps.len())),
                ],
            );
            // The person's confirmation of this call covers every step, and the steps run on a task
            // of their own.
            let confirmed = SessionCallConfirmation::is_confirmed();
            let task = tokio::spawn(SessionCallConfirmation::scope(
                confirmed,
                inner.clone().execute(executor, plan, batch_id.to_owned(), device_id.clone(), cancelled.clone()),
            ));
            // The task fails only when the runtime is shutting down, and then nobody reads this.
            let running: Running = task.map(|joined| joined.unwrap_or_else(|_| cancelled_result())).boxed().shared();
            state.tasks.insert(batch_id.to_owned(), (cancelled.clone(), running.clone()));
            running
        };
        let abandoned = OnDrop::new(move || cancelled.cancel());
        let result = running.await;
        abandoned.disarm();
        Ok(result)
    }

    /// A batch by id: the live one while it runs, else the kept result.
    pub fn read(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        let mut state = self.inner.state();
        self.inner.prune(&mut state);
        state.entries.get(batch_id).cloned().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!(
                    "No recent batch with this id; the daemon keeps the last {} of each device for an hour.",
                    Self::RETAINED_PER_DEVICE
                ),
            )
            .detail("batchId", batch_id)
        })
    }

    /// Cancels a running batch and waits for its result; a finished one is returned as is.
    pub async fn cancel(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        let running = self.inner.state().tasks.get(batch_id).cloned();
        if let Some((cancelled, running)) = running {
            cancelled.cancel();
            running.await;
        }
        self.read(batch_id)
    }

    /// A batch can outlive its caller. Retained results are no longer work.
    pub fn has_running_batches(&self) -> bool {
        !self.inner.state().tasks.is_empty()
    }

    /// Daemon shutdown: cancel every batch and wait for each.
    pub async fn shutdown(&self) {
        let running: Vec<(CancellationToken, Running)> = {
            let mut state = self.inner.state();
            state.closed = true;
            state.tasks.values().cloned().collect()
        };
        for (cancelled, _) in &running {
            cancelled.cancel();
        }
        for (_, running) in running {
            running.await;
        }
    }

    /// A batch stopped for running too long fails at the step it was on, with a timeout.
    pub fn over_budget(mut result: ActionPlanResult, budget: Duration) -> ActionPlanResult {
        if result.verdict != ActionPlanResultVerdict::Cancelled {
            return result;
        }
        result.verdict = ActionPlanResultVerdict::Failed;
        let cancelled =
            result.steps.iter_mut().find(|step| step.code.as_deref() == Some(ActionPlanStepResultCode::CANCELLED));
        if let Some(step) = cancelled {
            step.verdict = ActionPlanStepResultVerdict::Failed;
            step.code = Some(TrailErrorCode::Timeout.as_str().to_owned());
            step.message = Some(format!(
                "The batch ran longer than {} s, so it stopped here; split it into shorter batches.",
                Self::seconds(budget)
            ));
        }
        result
    }

    /// Seconds with at most two decimals, none when whole.
    pub fn seconds(duration: Duration) -> String {
        let text = format!("{:.2}", duration.as_secs_f64());
        text.trim_end_matches('0').trim_end_matches('.').to_owned()
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn execute(
        self: Arc<Self>,
        executor: ActionPlanExecutor,
        plan: ActionPlan,
        batch_id: String,
        device_id: DeviceId,
        cancelled: CancellationToken,
    ) -> ActionPlanResult {
        let watched = self.clone();
        let watched_id = batch_id.clone();
        let run = executor.run(&plan, &cancelled, |result| {
            if let Some(entry) = watched.state().entries.get_mut(&watched_id) {
                entry.result = result;
            }
            std::future::ready(())
        });
        tokio::pin!(run);
        let result = tokio::select! {
            biased;
            result = &mut run => result,
            () = self.clock.sleep_for(self.budget) => {
                self.state().over_budget.insert(batch_id.clone());
                LOG.info("Action batch ran past its budget", &[("batch", LogValue::id(&batch_id))]);
                cancelled.cancel();
                run.await
            }
        };
        let mut state = self.state();
        let result = if state.over_budget.remove(&batch_id) {
            DaemonActionBatchController::over_budget(result, self.budget)
        } else {
            result
        };
        if let Some(entry) = state.entries.get_mut(&batch_id) {
            entry.result = result.clone();
            entry.finished_at = Some((self.now)());
        }
        state.tasks.remove(&batch_id);
        if state.running_by_device.get(&device_id) == Some(&batch_id) {
            state.running_by_device.remove(&device_id);
        }
        LOG.info(
            "Action batch finished",
            &[("batch", LogValue::id(&batch_id)), ("verdict", LogValue::id(result.verdict.as_str()))],
        );
        result
    }

    /// Drops finished batches past the retention, and the oldest beyond the per-device limit.
    fn prune(&self, state: &mut State) {
        let cutoff = (self.now)().checked_sub(DaemonActionBatchController::RETENTION);
        if let Some(cutoff) = cutoff {
            state.entries.retain(|_, entry| entry.finished_at.is_none_or(|finished| finished >= cutoff));
        }
        let mut by_device: HashMap<&DeviceId, Vec<(SystemTime, &String)>> = HashMap::new();
        for (batch_id, entry) in &state.entries {
            if let Some(finished) = entry.finished_at {
                by_device.entry(&entry.device_id).or_default().push((finished, batch_id));
            }
        }
        let mut dropped = Vec::new();
        for mut finished in by_device.into_values() {
            if finished.len() > DaemonActionBatchController::RETAINED_PER_DEVICE {
                finished.sort();
                let over = finished.len() - DaemonActionBatchController::RETAINED_PER_DEVICE;
                dropped.extend(finished.into_iter().take(over).map(|(_, batch_id)| batch_id.clone()));
            }
        }
        for batch_id in dropped {
            state.entries.remove(&batch_id);
        }
    }
}

/// What a batch whose task was lost with the runtime answers.
fn cancelled_result() -> ActionPlanResult {
    ActionPlanResult {
        verdict: ActionPlanResultVerdict::Cancelled,
        started_at: SystemTime::UNIX_EPOCH,
        finished_at: None,
        stopped_at: None,
        steps: Vec::new(),
        synchronization: None,
    }
}
