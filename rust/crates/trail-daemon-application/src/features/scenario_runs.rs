//! Scenario Runs: at most one running per device, each holding one Session owner from its first
//! step to its verdict.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::{DaemonDeviceStateBoard, DaemonRuntimeService};
use trail_daemon_services::OpenedSession;
use trail_device::DeviceDescriptor;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{SessionCallConfirmation, SessionClaimKind, SessionOwnerRequest};
use trail_session::ActionPlan;
use trail_wire::ActionPlanClient;
use trail_workspace::{
    Scenario, ScenarioEnvironment, ScenarioEvidenceMode, ScenarioRun, ScenarioRunDevice, ScenarioRunRequest,
    ScenarioRunStarter, ScenarioRunStore, ScenarioRunner,
};

use crate::DaemonFeature;

static LOG: Logger = Logger::new(Area::Daemon, "scenario-run");

/// What a client asks to run: an already parsed Scenario with the file it came from.
#[derive(Debug)]
pub struct ScenarioRunStart {
    pub scenario: Scenario,
    pub source: String,
    pub file_name: String,
    /// The values provided for the Scenario's variables.
    pub environment: BTreeMap<String, String>,
    /// Whether every step records a fresh screenshot and snapshot, or only the one that failed.
    pub evidence: ScenarioEvidenceMode,
}

/// Names one Run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScenarioRunSelector {
    Run(String),
    Device(DeviceId),
}

struct Active {
    cancelled: CancellationToken,
    /// The verdict, once the Run has one and its Session is closed.
    finished: watch::Receiver<Option<ScenarioRun>>,
}

/// A Run whose Session is still opening (seconds on a cold device).
struct Starting {
    cancelled: CancellationToken,
    /// Its sender goes when the opening ends.
    opened: watch::Receiver<()>,
    /// Cancelled before its first step: `start` gives up instead of running.
    withdrawn: bool,
}

#[derive(Default)]
struct State {
    active: HashMap<String, Active>,
    starting: HashMap<String, Starting>,
    running_by_device: HashMap<DeviceId, String>,
    /// Set by `shutdown`: a start still opening its Session gives up instead of running.
    closed: bool,
}

impl State {
    fn forget(&mut self, run_id: &str, device_id: &DeviceId) {
        self.active.remove(run_id);
        self.starting.remove(run_id);
        if self.running_by_device.get(device_id).is_some_and(|running| running == run_id) {
            self.running_by_device.remove(device_id);
        }
    }
}

#[derive(Clone)]
struct Shared(Arc<Mutex<State>>);

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// Frees the device when the call that reserved it ends without starting a Run.
struct Reservation {
    state: Shared,
    run_id: String,
    device_id: DeviceId,
    started: bool,
}

impl Drop for Reservation {
    fn drop(&mut self) {
        if !self.started {
            self.state.lock().forget(&self.run_id, &self.device_id);
        }
    }
}

fn shutting_down() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down.")
}

fn withdrawn_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The Scenario was cancelled before its first step.")
}

/// Every change of a device's latest Run is published to `states` (the `scenarioRun` topic) as the
/// runner makes it. The Session holds the `scenarioRun` claim meanwhile, so no other client
/// changes the device, the one that started the Run included; everyone still reads it.
pub(crate) struct ScenarioRuns {
    runtime: Arc<DaemonRuntimeService>,
    clock: SharedClock,
    store: ScenarioRunStore,
    pub(crate) states: Arc<DaemonDeviceStateBoard<ScenarioRun>>,
    state: Shared,
}

impl ScenarioRuns {
    pub(crate) fn new(
        runtime: Arc<DaemonRuntimeService>,
        clock: SharedClock,
        product_data_directory: &std::path::Path,
    ) -> Self {
        Self {
            runtime,
            clock,
            store: ScenarioRunStore::new(product_data_directory.join("runs")),
            states: Arc::new(DaemonDeviceStateBoard::new()),
            state: Shared(Arc::default()),
        }
    }

    /// Starts a Run and returns it as it starts (every step `pending`). The Session is opened here,
    /// so a busy or absent device fails the request itself.
    pub(crate) async fn start(
        &self,
        start: ScenarioRunStart,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        client: ActionPlanClient<'_>,
    ) -> TrailResult<ScenarioRun> {
        let cancelled = CancellationToken::new();
        let (opened, opening) = watch::channel(());
        let run_id = uuid::Uuid::new_v4().to_string();
        // The device is reserved before the first wait, so a second start sees it busy.
        let (environment, plan, mut reservation) = {
            let mut state = self.state.lock();
            if state.closed {
                return Err(shutting_down());
            }
            if let Some(running) = state.running_by_device.get(device_id) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "A Scenario Run is already running on this device.",
                )
                .detail("runId", running.clone()));
            }
            let environment = ScenarioEnvironment::new(&start.scenario, &start.environment)?;
            let plan = trail_wire::scenario_plan(&start.scenario, &environment.values, client)?;
            state.running_by_device.insert(device_id.clone(), run_id.clone());
            state
                .starting
                .insert(run_id.clone(), Starting { cancelled: cancelled.clone(), opened: opening, withdrawn: false });
            let reservation = Reservation {
                state: self.state.clone(),
                run_id: run_id.clone(),
                device_id: device_id.clone(),
                started: false,
            };
            (environment, plan, reservation)
        };
        let session = tokio::select! {
            biased;
            () = cancelled.cancelled() => Err(withdrawn_error()),
            session = self.open(device_id, &owner, &plan, &start.scenario.app) => session,
        };
        drop(opened);

        // No wait from here to `active`: a cancel finds the Run either starting or running.
        let mut state = self.state.lock();
        let withdrawn = state.starting.remove(&run_id).is_some_and(|starting| starting.withdrawn);
        let refusal = if state.closed {
            Some(shutting_down())
        } else if withdrawn {
            Some(withdrawn_error())
        } else {
            None
        };
        let (descriptor, session) = match (session, refusal) {
            (Ok(opened), None) => opened,
            (Ok(_), Some(refusal)) => {
                drop(state);
                return Err(refusal);
            }
            (Err(error), _) => {
                drop(state);
                return Err(if withdrawn { withdrawn_error() } else { error });
            }
        };
        let runner = ScenarioRunner::new(self.store.clone(), self.clock.clone());
        let request = ScenarioRunRequest {
            run_id: run_id.clone(),
            scenario: start.scenario,
            file_name: start.file_name,
            source: start.source,
            environment,
            device: ScenarioRunDevice {
                id: device_id.as_str().to_owned(),
                platform: descriptor.platform,
                name: Some(descriptor.name),
            },
            started_by: Some(ScenarioRunStarter { client_kind: owner.client_kind, client_name: owner.client_name }),
            plan,
            evidence: start.evidence,
        };
        let initial = runner.initial_run(&request);
        self.states.publish(initial.clone(), device_id);
        let (verdict, finished) = watch::channel(None);
        state.active.insert(run_id.clone(), Active { cancelled: cancelled.clone(), finished });
        reservation.started = true;
        drop(state);
        LOG.info(
            "Scenario Run started",
            &[
                ("run", LogValue::id(&run_id)),
                ("device", LogValue::id(device_id.as_str())),
                ("steps", LogValue::public(request.scenario.steps.len())),
            ],
        );
        let (states, shared, device_id) = (self.states.clone(), self.state.clone(), device_id.clone());
        // The person's confirmation of this call covers the Run, which has a task of its own.
        let confirmed = SessionCallConfirmation::is_confirmed();
        tokio::spawn(SessionCallConfirmation::scope(confirmed, async move {
            let run = runner
                .run(&request, session.handle.access(), &cancelled, |run| {
                    states.publish(run, &device_id);
                    async {}
                })
                .await;
            session.handle.close();
            shared.lock().forget(&run_id, &device_id);
            LOG.info("Scenario Run finished", &[("run", LogValue::id(&run_id))]);
            // Nobody waits for the verdict unless a cancel does.
            let _unread = verdict.send(Some(run));
        }));
        Ok(initial)
    }

    async fn open(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        plan: &ActionPlan,
        application: &str,
    ) -> TrailResult<(DeviceDescriptor, OpenedSession)> {
        let Some(device) = self.runtime.known_device(device_id).await else {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "The device is not known to Trail."));
        };
        plan.require_erasure_confirmation(&device, "Scenario", Some(application))?;
        let session = self.runtime.open_session(device_id, owner).await?;
        // Released with the Session's lease.
        if let Err(error) = session.handle.acquire_claim(SessionClaimKind::ScenarioRun) {
            session.handle.close();
            return Err(error);
        }
        Ok((device, session))
    }

    pub(crate) fn read(&self, selector: &ScenarioRunSelector) -> TrailResult<ScenarioRun> {
        match selector {
            ScenarioRunSelector::Run(run_id) => self.read_run(run_id),
            ScenarioRunSelector::Device(device_id) => self.read_device(device_id),
        }
    }

    /// A Run by id: the live one while it runs, else its run.json.
    fn read_run(&self, run_id: &str) -> TrailResult<ScenarioRun> {
        if !ScenarioRunStore::is_valid_run_id(run_id) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A Run id is a lowercase UUID.")
                .detail("runId", run_id));
        }
        let device = {
            let state = self.state.lock();
            let running = |(_, id): &(&DeviceId, &String)| *id == run_id && state.active.contains_key(run_id);
            state.running_by_device.iter().find(running).map(|(device_id, _)| device_id.clone())
        };
        if let Some(latest) = device.and_then(|device| self.states.latest(&device))
            && latest.id == run_id
        {
            return Ok(latest);
        }
        self.store.read(run_id).map_err(|error| {
            LOG.debug(
                "Scenario Run not readable",
                &[("run", LogValue::id(run_id)), ("error", LogValue::error(&error))],
            );
            TrailError::new(TrailErrorCode::InvalidArgument, "No Scenario Run with this id.").detail("runId", run_id)
        })
    }

    /// The Run on a device now, else the last one there since the daemon started.
    fn read_device(&self, device_id: &DeviceId) -> TrailResult<ScenarioRun> {
        self.states.latest(device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::InvalidArgument, "No Scenario ran on this device since the daemon started.")
                .detail("deviceId", device_id.as_str())
        })
    }

    /// Cancels the named Run and waits for its verdict; a finished one is returned as is.
    pub(crate) async fn cancel(&self, selector: &ScenarioRunSelector) -> TrailResult<ScenarioRun> {
        match selector {
            ScenarioRunSelector::Run(run_id) => self.cancel_run(run_id).await,
            ScenarioRunSelector::Device(device_id) => {
                let Some(run_id) = self.running_on(device_id) else { return self.read_device(device_id) };
                if self.withdraw_start(&run_id).await {
                    return self.read_device(device_id);
                }
                self.cancel_run(&run_id).await
            }
        }
    }

    fn running_on(&self, device_id: &DeviceId) -> Option<String> {
        self.state.lock().running_by_device.get(device_id).cloned()
    }

    pub(crate) async fn discard_instance(&self, id: DeviceId, caller: Option<&SessionOwnerRequest>) -> TrailResult<()> {
        let disposal = {
            let state = self.state.lock();
            if let Some(run_id) = state.running_by_device.get(&id) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "Cancel the active Scenario Run before discarding this instance.",
                )
                .detail("runId", run_id.clone()));
            }
            self.runtime.begin_instance_discard(id, caller)?
        };
        disposal.await
    }

    async fn cancel_run(&self, run_id: &str) -> TrailResult<ScenarioRun> {
        let running = self.state.lock().active.get(run_id).map(|run| (run.cancelled.clone(), run.finished.clone()));
        let Some((cancelled, finished)) = running else { return self.read_run(run_id) };
        cancelled.cancel();
        match verdict(finished).await {
            Some(run) => Ok(run),
            None => self.read_run(run_id),
        }
    }

    /// Keeps a Run still opening its Session from ever starting. Waits for the opening to end, so
    /// nothing it took is taken after this returns. False when the Run is not in that phase.
    async fn withdraw_start(&self, run_id: &str) -> bool {
        let mut opened = {
            let mut state = self.state.lock();
            let Some(starting) = state.starting.get_mut(run_id) else { return false };
            starting.withdrawn = true;
            starting.cancelled.cancel();
            starting.opened.clone()
        };
        // Ends with an error when the opening drops its sender, which is what is awaited.
        while opened.changed().await.is_ok() {}
        true
    }
}

/// `None` when the Run's task went away without one.
async fn verdict(mut finished: watch::Receiver<Option<ScenarioRun>>) -> Option<ScenarioRun> {
    finished.wait_for(Option::is_some).await.ok().and_then(|run| run.clone())
}

#[async_trait]
impl DaemonFeature for ScenarioRuns {
    fn blocks_retirement(&self) -> bool {
        !self.state.lock().running_by_device.is_empty()
    }

    /// The person takes the device back: a Run on it ends first.
    async fn yield_device(&self, device_id: &DeviceId) {
        let Some(run_id) = self.running_on(device_id) else { return };
        if self.withdraw_start(&run_id).await {
            return;
        }
        let running = self.state.lock().active.get(&run_id).map(|run| (run.cancelled.clone(), run.finished.clone()));
        if let Some((cancelled, finished)) = running {
            cancelled.cancel();
            verdict(finished).await;
        }
    }

    /// Every Run is cancelled and writes its verdict before its Session closes.
    async fn shutdown(&self) {
        let running: Vec<_> = {
            let mut state = self.state.lock();
            state.closed = true;
            state.active.values().map(|run| (run.cancelled.clone(), run.finished.clone())).collect()
        };
        for (cancelled, _) in &running {
            cancelled.cancel();
        }
        for (_, finished) in running {
            verdict(finished).await;
        }
    }
}

impl ScenarioRuns {
    pub(crate) fn run_directory(&self, run_id: &str) -> PathBuf {
        self.store.directory(run_id)
    }
}
