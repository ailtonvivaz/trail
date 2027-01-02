//! The Session's view of which application is in front. Push events are the hot source; pulls only
//! bootstrap and recover it.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::sync::Notify;
use tokio::task::{AbortHandle, JoinError};
use trail_base::{
    EventStream, OnDrop, RetryBackoff, SharedClock, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ApplicationContextObservation, ApplicationPresenceExt, ApplicationPresenceReducer, ApplicationPresenceSnapshot,
    ApplicationSelectionKey, ApplicationSurface, ApplicationTarget, DeviceSessionConnection,
};

use super::application_context_demand::ApplicationContextDemand;
use super::application_context_snapshot_stream::{ApplicationContextSnapshotHub, ApplicationContextSnapshotStream};

static LOG: Logger = Logger::new(Area::Runtime, "application-context");

/// How often a healthy context is read on top of an open observation. A degraded one is read either
/// way.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ApplicationContextHeartbeat {
    /// The read tells what the observation does not.
    EveryInterval,
    /// The observation tells everything the read does, and the read is expensive for the device:
    /// one within an interval of each change, then ever further apart while nothing changes.
    RarerWhenQuiet,
    /// The observation is itself a reading of the device on a cadence.
    Never,
}

/// Platform events of the application context; the first error ends it.
pub type ApplicationContextObservationStream = EventStream<TrailResult<ApplicationContextObservation>>;

#[async_trait]
pub trait ApplicationContextConnection: DeviceSessionConnection {
    /// A single-application target always has its application under test selected, even
    /// before the first frame or when a different client acquires the next Session.
    fn fixed_application_id(&self) -> Option<&str> {
        None
    }

    /// Hot platform events. Ending or failing marks the context degraded until reconciliation.
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream>;

    /// Authoritative bootstrap/recovery read. It is never part of a healthy action hot path.
    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation>;

    /// Who watches this context, handed over once before the first read. A platform that polls for
    /// the context keeps its shortest cadence only while watched; the default ignores it.
    async fn use_application_context_demand(&self, demand: Arc<ApplicationContextDemand>) {
        let _ = demand;
    }

    fn application_context_heartbeat(&self) -> ApplicationContextHeartbeat {
        ApplicationContextHeartbeat::EveryInterval
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ApplicationContextHealth {
    Starting,
    Healthy,
    Recovering,
    PullOnly,
    Stopped,
}

impl ApplicationContextHealth {
    pub const ALL: [Self; 5] = [Self::Starting, Self::Healthy, Self::Recovering, Self::PullOnly, Self::Stopped];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Starting => "starting",
            Self::Healthy => "healthy",
            Self::Recovering => "recovering",
            Self::PullOnly => "pullOnly",
            Self::Stopped => "stopped",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct ApplicationContextMetrics {
    pub event_count: u64,
    pub pull_count: u64,
    pub recovery_count: u64,
    pub ignored_observation_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationContextSnapshot {
    pub surface: ApplicationSurface,
    /// Every application on screen, the focused one first.
    pub visible_application_ids: Vec<String>,
    pub selected_application_id: Option<String>,
    pub application_presence: Option<ApplicationPresenceSnapshot>,
    /// The application that draws the Home screen, when the platform knows it.
    pub home_application_id: Option<String>,
    pub generation: Option<u64>,
    pub sequence: Option<u64>,
    pub observed_at_monotonic_nanoseconds: Option<u64>,
    pub health: ApplicationContextHealth,
    pub last_failure_code: Option<TrailErrorCode>,
    pub metrics: ApplicationContextMetrics,
}

impl ApplicationContextSnapshot {
    /// The application input and reading belong to: the one in front, the package drawing a
    /// system surface, or the Home screen's application.
    pub fn focused_owner(&self) -> Option<&str> {
        match &self.surface {
            ApplicationSurface::Application(identifier) => Some(identifier),
            ApplicationSurface::SystemUi { owner } => owner.as_deref(),
            ApplicationSurface::Home => self.home_application_id.as_deref(),
            ApplicationSurface::Unknown => None,
        }
    }
}

/// How a surface is named in errors and logs.
pub trait ApplicationSurfaceDiagnostics {
    fn diagnostic_value(&self) -> &str;
    /// The detail an `application_not_foreground` error carries to name the app in front, empty
    /// when the daemon does not know one or it is `application_id` itself.
    fn foreground_application_detail(&self, application_id: Option<&str>) -> Vec<TrailErrorDetail>;
}

impl ApplicationSurfaceDiagnostics for ApplicationSurface {
    fn diagnostic_value(&self) -> &str {
        match self {
            Self::Application(identifier) => identifier,
            Self::Home => "home",
            Self::SystemUi { .. } => "system_ui",
            Self::Unknown => "unknown",
        }
    }

    fn foreground_application_detail(&self, application_id: Option<&str>) -> Vec<TrailErrorDetail> {
        match self.foreground_application_id() {
            Some(identifier) if Some(identifier) != application_id => {
                vec![TrailErrorDetail::new("foregroundApplicationId", identifier)]
            }
            _ => Vec::new(),
        }
    }
}

/// Why a reconciliation gave no observation.
enum ReconcileFailure {
    /// The context stopped while it ran.
    Cancelled,
    Failed(TrailError),
}

impl ReconcileFailure {
    fn into_error(self) -> TrailError {
        match self {
            Self::Cancelled => cancelled(),
            Self::Failed(error) => error,
        }
    }
}

fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The application context stopped.")
}

type Reconciliation = Shared<BoxFuture<'static, Result<ApplicationContextObservation, Option<TrailError>>>>;

struct Recovery {
    id: u64,
    result: Reconciliation,
    abort: AbortHandle,
}

/// A task every caller of `stop` can wait for.
#[derive(Clone)]
struct Drain {
    done: Shared<BoxFuture<'static, ()>>,
    abort: AbortHandle,
}

impl Drain {
    fn spawn(future: impl Future<Output = ()> + Send + 'static) -> Self {
        let handle = tokio::spawn(future);
        let abort = handle.abort_handle();
        let done = handle
            .map(|joined| {
                if let Err(error) = joined
                    && error.is_panic()
                {
                    LOG.fault("Application context task panicked", &[("error", LogValue::private(error))]);
                }
            })
            .boxed()
            .shared();
        Self { done, abort }
    }
}

struct State {
    observation: Option<ApplicationContextObservation>,
    fixed_application_id: Option<String>,
    selections: HashMap<ApplicationSelectionKey, String>,
    application_presence: Option<ApplicationPresenceSnapshot>,
    health: ApplicationContextHealth,
    last_failure_code: Option<TrailErrorCode>,
    metrics: ApplicationContextMetrics,
    observer: Option<Drain>,
    heartbeat: Option<Drain>,
    recovery: Option<Recovery>,
    next_recovery: u64,
    stopped: bool,
    /// The observation stream is being consumed (it ends on an error or when the platform closes
    /// it, and is opened again).
    observing: bool,
    /// An application a launch, activation or reset brought up that was not yet seen in front
    /// when its confirmation gave up, with the instant until which a screen read still waits for
    /// it. A cold launch can outlast the confirmation (a physical iPhone reads its process list
    /// in ~0.7 s, slower right after the Session opened), and a read right after it must not
    /// refuse an app that is still coming up.
    pending_foreground: Option<(String, u64)>,
    /// The relaunch the observation is followed for, from before it was asked for.
    relaunch: Option<Relaunch>,
}

/// What the observation told of an application since its relaunch was about to be asked for.
struct Relaunch {
    application_id: String,
    requested_at_monotonic_nanoseconds: u64,
    /// When the platform had ended the process; `None` until then.
    terminated_at_monotonic_nanoseconds: Option<u64>,
    /// The observation told an end of the process since the request.
    ended: bool,
    returned: bool,
}

impl Relaunch {
    /// Only an observation tells it: a read says what is in front, not that the process is another.
    /// One that arrives late is from when it happened: in front before the process to replace was
    /// gone is that process, even one that crashed and came back in between.
    fn observe(&mut self, observation: &ApplicationContextObservation) {
        let observed_at = observation.observed_at_monotonic_nanoseconds;
        if observed_at < self.requested_at_monotonic_nanoseconds {
            return;
        }
        let run_state = observation.run_state.as_ref();
        self.ended |= run_state.and_then(|state| state.is_running(&self.application_id)) == Some(false);
        self.returned = self.ended
            && self.terminated_at_monotonic_nanoseconds.is_some_and(|terminated_at| observed_at >= terminated_at)
            && observation.surface.foreground_application_id() == Some(self.application_id.as_str());
    }
}

impl State {
    fn selected_application_id(&self) -> Option<&String> {
        self.fixed_application_id.as_ref().or_else(|| self.selections.get(&ApplicationSelectionKey::Shared))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ObservationSource {
    Event,
    Pull,
}

struct Inner {
    connection: Arc<dyn ApplicationContextConnection>,
    clock: SharedClock,
    snapshot_hub: ApplicationContextSnapshotHub,
    heartbeat_interval_nanoseconds: u64,
    degraded_interval_nanoseconds: u64,
    degraded_ceiling_nanoseconds: u64,
    /// The context changed or degraded: a heartbeat grown far apart comes back to its interval.
    changed: Notify,
    /// A followed relaunch went on, or nothing observes it any more.
    relaunch_changed: Notify,
    state: Mutex<State>,
}

/// Session-owned reducer. Cloning gives another handle to the same context. It runs until `stop`.
#[derive(Clone)]
pub struct SessionApplicationContext(Arc<Inner>);

impl SessionApplicationContext {
    const FOREGROUND_POLL_NANOSECONDS: u64 = 100_000_000;
    /// How long the observation has to show a relaunch before the context is read for it. On an iOS
    /// Simulator the process ends about 0.1 s after the request and the app is back 0.15 s later.
    const RELAUNCH_OBSERVATION_NANOSECONDS: u64 = 1_000_000_000;
    /// How far apart the reads of a quiet context get, in heartbeat intervals.
    const QUIET_CEILING_INTERVALS: u64 = 12;

    /// How long after a launch's confirmation gave up a screen read keeps waiting for the app.
    pub const PENDING_FOREGROUND_GRACE_NANOSECONDS: u64 = 5_000_000_000;
    pub const DEFAULT_HEARTBEAT_INTERVAL_NANOSECONDS: u64 = 10_000_000_000;
    pub const DEFAULT_DEGRADED_INTERVAL_NANOSECONDS: u64 = 2_000_000_000;
    pub const DEFAULT_DEGRADED_CEILING_NANOSECONDS: u64 = 30_000_000_000;

    pub fn new(connection: Arc<dyn ApplicationContextConnection>, clock: SharedClock) -> Self {
        Self::with_intervals(
            connection,
            clock,
            Self::DEFAULT_HEARTBEAT_INTERVAL_NANOSECONDS,
            Self::DEFAULT_DEGRADED_INTERVAL_NANOSECONDS,
            Self::DEFAULT_DEGRADED_CEILING_NANOSECONDS,
        )
    }

    pub fn with_intervals(
        connection: Arc<dyn ApplicationContextConnection>,
        clock: SharedClock,
        heartbeat_interval_nanoseconds: u64,
        degraded_interval_nanoseconds: u64,
        degraded_ceiling_nanoseconds: u64,
    ) -> Self {
        let fixed_application_id = connection.fixed_application_id().map(str::to_owned);
        Self(Arc::new(Inner {
            connection,
            clock,
            snapshot_hub: ApplicationContextSnapshotHub::default(),
            heartbeat_interval_nanoseconds,
            degraded_interval_nanoseconds,
            degraded_ceiling_nanoseconds,
            changed: Notify::new(),
            relaunch_changed: Notify::new(),
            state: Mutex::new(State {
                observation: None,
                fixed_application_id,
                selections: HashMap::new(),
                application_presence: None,
                health: ApplicationContextHealth::Starting,
                last_failure_code: None,
                metrics: ApplicationContextMetrics::default(),
                observer: None,
                heartbeat: None,
                recovery: None,
                next_recovery: 0,
                stopped: false,
                observing: false,
                pending_foreground: None,
                relaunch: None,
            }),
        }))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update is complete before the lock is released.
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A first read that fails leaves the context `unknown` and degraded, retried on the degraded
    /// interval: a Session whose guest answers slowly (a large log right after boot) still streams
    /// and takes input, and its context arrives once a read succeeds.
    pub async fn start(&self) -> TrailResult<()> {
        {
            let state = self.lock();
            if state.observer.is_some() || state.heartbeat.is_some() || state.stopped {
                return Ok(());
            }
        }
        self.0.connection.use_application_context_demand(self.0.snapshot_hub.demand()).await;
        match self.reconcile(false).await {
            Ok(initial) => self.apply(initial, ObservationSource::Pull),
            Err(ReconcileFailure::Cancelled) => return Err(cancelled()),
            Err(ReconcileFailure::Failed(error)) => self.degrade(error.code),
        }
        let observer = self.clone();
        let heartbeat = self.clone();
        let mut state = self.lock();
        state.observer = Some(Drain::spawn(async move { observer.consume_events().await }));
        state.heartbeat = Some(Drain::spawn(async move { heartbeat.run_heartbeat().await }));
        Ok(())
    }

    pub fn restore_selections(&self, selections: HashMap<ApplicationSelectionKey, String>) {
        let mut state = self.lock();
        if state.fixed_application_id.is_none() {
            state.selections = selections;
        }
    }

    pub fn select(&self, target: &ApplicationTarget) -> TrailResult<String> {
        self.select_for(target, &ApplicationSelectionKey::Shared)
    }

    pub fn select_for(&self, target: &ApplicationTarget, key: &ApplicationSelectionKey) -> TrailResult<String> {
        let mut state = self.lock();
        match target {
            ApplicationTarget::Identifier(identifier) => {
                if let Some(fixed) = &state.fixed_application_id {
                    if fixed == identifier {
                        return Ok(fixed.clone());
                    }
                    return Err(TrailError::new(
                        TrailErrorCode::ApplicationNotInstalled,
                        "This target runs a different application.",
                    ));
                }
                state.selections.insert(key.clone(), identifier.clone());
                if state.pending_foreground.as_ref().is_some_and(|(pending, _)| pending != identifier) {
                    state.pending_foreground = None;
                }
                if *key == ApplicationSelectionKey::Shared
                    && let Some(observation) = &state.observation
                {
                    state.application_presence = Some(ApplicationPresenceReducer::reduce(
                        Some(identifier),
                        state.application_presence.as_ref(),
                        observation,
                    ));
                }
                self.publish_snapshot(&state);
                Ok(identifier.clone())
            }
            ApplicationTarget::Foreground => state
                .observation
                .as_ref()
                .and_then(|observation| observation.surface.foreground_application_id())
                .map(str::to_owned)
                .ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::ApplicationNotForeground,
                        "No foreground application is available for semantic input.",
                    )
                }),
        }
    }

    /// Waits until `application_id` is the observed foreground surface, pulling a fresh
    /// observation between short pauses. A platform reports a launch as done when the app starts
    /// (Android's `am start -W`), before the windows the context observes have switched, so input
    /// sent right after a launch would still see the previous app. Returns whether the app was
    /// observed in front before the deadline; a system surface over it (a permission dialog) keeps
    /// it hidden, which is not a failure of the launch. A failed pull is recorded like the
    /// heartbeat's.
    pub async fn await_foreground(&self, application_id: &str, timeout_nanoseconds: u64) -> TrailResult<bool> {
        self.await_foreground_polling(application_id, timeout_nanoseconds, Self::FOREGROUND_POLL_NANOSECONDS).await
    }

    /// Follows `application_id` in the observation from now on, and says whether it does. Called
    /// right before its process is ended for a relaunch, so that
    /// [`Self::await_foreground_after_relaunch`] can take that end and the app in front again as the
    /// confirmation; [`Self::relaunch_terminated`] comes between the two. A read confirms the
    /// relaunch of an app not known to run in front, whose end the observation does not show, and
    /// every one where the observation tells less than a read.
    pub fn expect_relaunch(&self, application_id: &str) -> bool {
        let mut state = self.lock();
        let runs_in_front = state.observation.as_ref().is_some_and(|observation| {
            let runs = observation.run_state.as_ref().and_then(|run_state| run_state.is_running(application_id));
            runs == Some(true) && observation.surface.foreground_application_id() == Some(application_id)
        });
        let follows = runs_in_front
            && self.0.connection.application_context_heartbeat() == ApplicationContextHeartbeat::RarerWhenQuiet;
        state.relaunch = follows.then(|| Relaunch {
            application_id: application_id.to_owned(),
            requested_at_monotonic_nanoseconds: self.0.clock.now(),
            terminated_at_monotonic_nanoseconds: None,
            ended: false,
            returned: false,
        });
        follows
    }

    /// The process of the followed relaunch is gone and the app was not opened again yet: in front
    /// from now on, it is the new one.
    pub fn relaunch_terminated(&self) {
        if let Some(relaunch) = &mut self.lock().relaunch {
            relaunch.terminated_at_monotonic_nanoseconds = Some(self.0.clock.now());
        }
    }

    /// Waits for the observation to show the followed relaunch of `application_id`. `false` when
    /// it did not in time, or nothing is followed or observed.
    async fn observed_relaunch(&self, application_id: &str, deadline: u64) -> bool {
        let clock = &self.0.clock;
        let deadline = deadline.min(clock.now().saturating_add(Self::RELAUNCH_OBSERVATION_NANOSECONDS));
        loop {
            let changed = self.0.relaunch_changed.notified();
            {
                let mut state = self.lock();
                let healthy = !state.stopped && state.health == ApplicationContextHealth::Healthy;
                let followed = state.relaunch.as_ref().filter(|relaunch| relaunch.application_id == application_id);
                match followed.map(|relaunch| relaunch.returned) {
                    Some(true) => {
                        state.relaunch = None;
                        if state.pending_foreground.as_ref().is_some_and(|(pending, _)| pending == application_id) {
                            state.pending_foreground = None;
                        }
                        return true;
                    }
                    Some(false) if healthy && clock.now() < deadline => {}
                    _ => {
                        state.relaunch = None;
                        return false;
                    }
                }
            }
            tokio::select! {
                () = changed => {}
                () = clock.sleep_until(deadline) => {}
            }
        }
    }

    /// A relaunch replaces the process even when the bundle identifier stays the same. Neither
    /// the cached surface nor a pull already in flight can confirm the replacement is in front.
    pub async fn await_foreground_after_relaunch(
        &self,
        application_id: &str,
        timeout_nanoseconds: u64,
    ) -> TrailResult<bool> {
        self.wait_for_foreground(application_id, timeout_nanoseconds, Self::FOREGROUND_POLL_NANOSECONDS, true).await
    }

    pub async fn await_foreground_polling(
        &self,
        application_id: &str,
        timeout_nanoseconds: u64,
        poll_nanoseconds: u64,
    ) -> TrailResult<bool> {
        self.wait_for_foreground(application_id, timeout_nanoseconds, poll_nanoseconds, false).await
    }

    async fn wait_for_foreground(
        &self,
        application_id: &str,
        timeout_nanoseconds: u64,
        poll_nanoseconds: u64,
        relaunch: bool,
    ) -> TrailResult<bool> {
        let clock = &self.0.clock;
        let deadline = clock.now().saturating_add(timeout_nanoseconds);
        if relaunch && self.observed_relaunch(application_id, deadline).await {
            return Ok(true);
        }
        let mut needs_refresh = relaunch;
        let mut first_pull = true;
        loop {
            let predates_relaunch = {
                let mut state = self.lock();
                let in_front = state.observation.as_ref().and_then(|o| o.surface.foreground_application_id())
                    == Some(application_id);
                if in_front && !needs_refresh {
                    if state.pending_foreground.as_ref().is_some_and(|(pending, _)| pending == application_id) {
                        state.pending_foreground = None;
                    }
                    return Ok(true);
                }
                if state.stopped || clock.now() >= deadline {
                    // The next operation must reconcile if no post-launch read answered.
                    if needs_refresh && state.health == ApplicationContextHealth::Healthy {
                        self.mark_degraded(&mut state, TrailErrorCode::Timeout);
                    }
                    state.pending_foreground = Some((
                        application_id.to_owned(),
                        clock.now().saturating_add(Self::PENDING_FOREGROUND_GRACE_NANOSECONDS),
                    ));
                    return Ok(false);
                }
                relaunch && first_pull && state.recovery.is_some()
            };
            if !relaunch || !first_pull {
                clock.sleep_until(clock.now().saturating_add(poll_nanoseconds).min(deadline)).await;
            }
            first_pull = false;
            let read = tokio::select! {
                result = self.reconcile(false) => result,
                () = clock.sleep_until(deadline), if relaunch => continue,
            };
            match read {
                Ok(observation) => {
                    self.apply(observation, ObservationSource::Pull);
                    needs_refresh = predates_relaunch;
                }
                Err(ReconcileFailure::Cancelled) => return Err(cancelled()),
                Err(ReconcileFailure::Failed(error)) => self.degrade(error.code),
            }
        }
    }

    pub fn clear_selection(&self, application_id: &str) {
        self.clear_selection_for(application_id, &ApplicationSelectionKey::Shared);
    }

    /// Drops the selection of `key` when it is `application_id`.
    pub fn clear_selection_for(&self, application_id: &str, key: &ApplicationSelectionKey) {
        let mut state = self.lock();
        if state.pending_foreground.as_ref().is_some_and(|(pending, _)| pending == application_id) {
            state.pending_foreground = None;
        }
        if state.selections.get(key).map(String::as_str) != Some(application_id) {
            return;
        }
        state.selections.remove(key);
        let targeted = state.application_presence.as_ref().and_then(|p| p.target_application_id.as_deref())
            == Some(application_id);
        if *key == ApplicationSelectionKey::Shared
            && targeted
            && let Some(observation) = &state.observation
        {
            state.application_presence =
                Some(ApplicationPresenceReducer::reduce(None, state.application_presence.as_ref(), observation));
        }
        self.publish_snapshot(&state);
    }

    pub fn require_unchanged(&self, expected_application_id: &str, since_sequence: u64) -> TrailResult<()> {
        let state = self.lock();
        let Some(observation) = &state.observation else {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "Application context is not initialized.",
            ));
        };
        let observed = match &observation.surface {
            ApplicationSurface::Application(identifier) => Some(identifier.as_str()),
            ApplicationSurface::SystemUi { owner } => owner.as_deref(),
            ApplicationSurface::Home | ApplicationSurface::Unknown => None,
        };
        if observed != Some(expected_application_id) || observation.sequence != since_sequence {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationContextChanged,
                "Application context changed before input dispatch.",
            )
            .detail("expected", expected_application_id)
            .detail("observed", observation.surface.diagnostic_value())
            .detail("sequence", observation.sequence.to_string()));
        }
        Ok(())
    }

    /// The cached observation puts another app in front of `application_id`: before an action
    /// refuses, one fresh pull and a short wait for it. The cache trails a launch Trail did not
    /// make (`devicectl process launch --terminate-existing`): the old process is gone and the new
    /// one is not yet seen in front, and the heartbeat only reads again seconds later. Leaves no
    /// pending launch behind. Returns whether the app is in front now.
    pub async fn confirm_foreground(&self, application_id: &str) -> bool {
        self.confirm_foreground_within(application_id, 1_500_000_000).await
    }

    pub async fn confirm_foreground_within(&self, application_id: &str, timeout_nanoseconds: u64) -> bool {
        let had_pending = {
            let state = self.lock();
            if state.stopped {
                return false;
            }
            state.pending_foreground.is_some()
        };
        let in_front = match self.await_foreground(application_id, timeout_nanoseconds).await {
            Ok(in_front) => in_front,
            Err(error) => {
                LOG.debug(
                    "Foreground confirmation stopped",
                    &[("applicationId", LogValue::hash(application_id)), ("error", LogValue::public(error.code))],
                );
                false
            }
        };
        if !in_front && !had_pending {
            self.lock().pending_foreground = None;
        }
        in_front
    }

    /// What element input is grounded on: the foreground app, or the package that draws a system
    /// surface over it (a permission dialog), so a dialog's buttons can be tapped by text or ID.
    /// The last value says it is such a surface, which keeps the package from becoming the
    /// selected application.
    pub fn input_application(&self) -> TrailResult<(String, u64, bool)> {
        {
            let state = self.lock();
            if let Some(observation) = &state.observation
                && let ApplicationSurface::SystemUi { owner: Some(owner) } = &observation.surface
            {
                return Ok((owner.clone(), observation.sequence, true));
            }
        }
        let (identifier, sequence) = self.current_application()?;
        Ok((identifier, sequence, false))
    }

    /// The application in front and the sequence of the observation that says so.
    pub fn current_application(&self) -> TrailResult<(String, u64)> {
        let state = self.lock();
        state
            .observation
            .as_ref()
            .and_then(|observation| {
                let identifier = observation.surface.foreground_application_id()?;
                Some((identifier.to_owned(), observation.sequence))
            })
            .ok_or_else(|| {
                TrailError::new(TrailErrorCode::ApplicationNotForeground, "No foreground application is available.")
            })
    }

    /// `application_id`'s presence for a screen read, or `None` before the first observation. The
    /// selected application keeps its history (an app seen in front and then Home is inferred
    /// background); any other application is reduced from the latest observation alone, so without
    /// evidence it stays `unknown`. A presence that would refuse the read is confirmed by one fresh
    /// pull first: the push stream may still trail a launch that just happened. An app whose launch
    /// confirmation gave up moments ago is still coming up: the read waits for it in front until
    /// the grace deadline instead of refusing (one wait per launch).
    pub async fn presence_for_reading(&self, application_id: &str) -> Option<ApplicationPresenceSnapshot> {
        let current = self.presence_of(application_id)?;
        if current.presence.draws_readable_screen() || self.lock().stopped {
            return Some(current);
        }
        match self.reconcile(false).await {
            Ok(observation) => self.apply(observation, ObservationSource::Pull),
            Err(ReconcileFailure::Cancelled) => return Some(current),
            Err(ReconcileFailure::Failed(error)) => {
                // The cached presence stands; the failure is kept like a heartbeat's, so a broken
                // context shows in its health instead of passing silently.
                self.degrade(error.code);
                return Some(current);
            }
        }
        let refreshed = self.presence_of(application_id);
        if refreshed.as_ref().is_some_and(|p| !p.presence.draws_readable_screen()) {
            let pending = {
                let mut state = self.lock();
                match &state.pending_foreground {
                    Some((pending, deadline)) if pending == application_id => {
                        let deadline = *deadline;
                        state.pending_foreground = None;
                        Some(deadline)
                    }
                    _ => None,
                }
            };
            let now = self.0.clock.now();
            if let Some(deadline) = pending
                && now < deadline
            {
                if let Err(error) = self.await_foreground(application_id, deadline - now).await {
                    // Only a stopped context reaches here (a failed pull is recorded inside the
                    // wait).
                    LOG.debug("Pending foreground wait stopped", &[("error", LogValue::public(error.code))]);
                    return self.presence_of(application_id);
                }
                // A wait that ran out is this launch's last chance: the next read refuses at once.
                self.lock().pending_foreground = None;
            }
        }
        self.presence_of(application_id)
    }

    fn presence_of(&self, application_id: &str) -> Option<ApplicationPresenceSnapshot> {
        let state = self.lock();
        let observation = state.observation.as_ref()?;
        if state.selected_application_id().map(String::as_str) == Some(application_id)
            && let Some(presence) = &state.application_presence
        {
            return Some(presence.clone());
        }
        Some(ApplicationPresenceReducer::reduce(Some(application_id), None, observation))
    }

    /// An explicit target may have just been brought forward outside Trail. Only a conflicting or
    /// degraded observation needs a pull before resolving the operation.
    pub async fn operation_snapshot(
        &self,
        key: &ApplicationSelectionKey,
        requested: Option<&str>,
    ) -> TrailResult<ApplicationContextSnapshot> {
        let is_recovery = {
            let state = self.lock();
            let current = self.snapshot_of(&state, key);
            let conflicting = requested.is_some() && requested != current.focused_owner();
            if state.stopped || !(current.health != ApplicationContextHealth::Healthy || conflicting) {
                return Ok(current);
            }
            state.health != ApplicationContextHealth::Healthy
        };
        match self.reconcile(is_recovery).await {
            Ok(observation) => self.apply(observation, ObservationSource::Pull),
            Err(ReconcileFailure::Cancelled) => return Err(cancelled()),
            Err(failure) => {
                let error = failure.into_error();
                self.degrade(error.code);
                return Err(error);
            }
        }
        Ok(self.snapshot_for(key))
    }

    pub fn snapshot(&self) -> ApplicationContextSnapshot {
        self.snapshot_for(&ApplicationSelectionKey::Shared)
    }

    pub fn snapshot_for(&self, key: &ApplicationSelectionKey) -> ApplicationContextSnapshot {
        self.snapshot_of(&self.lock(), key)
    }

    fn snapshot_of(&self, state: &State, key: &ApplicationSelectionKey) -> ApplicationContextSnapshot {
        let selected = state.fixed_application_id.as_ref().or_else(|| state.selections.get(key));
        let presence = if *key == ApplicationSelectionKey::Shared {
            state.application_presence.clone()
        } else {
            state
                .observation
                .as_ref()
                .map(|observation| ApplicationPresenceReducer::reduce(selected.map(String::as_str), None, observation))
        };
        let observation = state.observation.as_ref();
        ApplicationContextSnapshot {
            surface: observation.map_or(ApplicationSurface::Unknown, |o| o.surface.clone()),
            visible_application_ids: observation.map_or_else(Vec::new, |o| o.visible_application_ids.clone()),
            selected_application_id: selected.cloned(),
            application_presence: presence,
            home_application_id: observation.and_then(|o| o.home_application_id.clone()),
            generation: observation.map(|o| o.generation),
            sequence: observation.map(|o| o.sequence),
            observed_at_monotonic_nanoseconds: observation.map(|o| o.observed_at_monotonic_nanoseconds),
            health: state.health,
            last_failure_code: state.last_failure_code,
            metrics: state.metrics,
        }
    }

    /// Observes this Session's already-reduced application context without opening another
    /// platform observer, lease, or owner. The current snapshot is always the first value.
    pub fn observe_snapshots(&self) -> ApplicationContextSnapshotStream {
        self.observe_snapshots_for(&ApplicationSelectionKey::Shared)
    }

    pub fn observe_snapshots_for(&self, key: &ApplicationSelectionKey) -> ApplicationContextSnapshotStream {
        let state = self.lock();
        self.0.snapshot_hub.subscribe(self.snapshot_of(&state, key), key.clone())
    }

    pub fn snapshot_subscriber_count(&self) -> usize {
        self.0.snapshot_hub.subscriber_count()
    }

    /// Ends observation and heartbeat and closes every snapshot stream. Safe to call again and from
    /// several places at once; dropping the call does not stop it halfway.
    pub async fn stop(&self) {
        let context = self.clone();
        trail_base::run_to_completion(async move { context.drain().await }).await;
    }

    async fn drain(&self) {
        let (observer, heartbeat, recovery) = {
            let mut state = self.lock();
            if !state.stopped {
                state.stopped = true;
                state.health = ApplicationContextHealth::Stopped;
                self.0.relaunch_changed.notify_one();
                for drain in [&state.observer, &state.heartbeat].into_iter().flatten() {
                    drain.abort.abort();
                }
                if let Some(recovery) = &state.recovery {
                    recovery.abort.abort();
                }
            }
            // The handles stay until every caller can observe the same completed drain: a second
            // concurrent stop must not return merely because the first one already set `stopped`.
            (state.observer.clone(), state.heartbeat.clone(), state.recovery.as_ref().map(|r| r.result.clone()))
        };
        if let Some(observer) = observer {
            observer.done.await;
        }
        if let Some(heartbeat) = heartbeat {
            heartbeat.done.await;
        }
        if let Some(recovery) = recovery {
            // Its outcome no longer matters; only that it ended.
            let _ = recovery.await;
        }
        let mut state = self.lock();
        state.observer = None;
        state.heartbeat = None;
        state.recovery = None;
        self.0.snapshot_hub.finish(|key| self.snapshot_of(&state, key));
    }

    /// Follows the platform's observation until the context stops. One hiccup of the link is
    /// enough to end it, and without it a change in front is only seen at the next heartbeat, so it
    /// is opened again on the delay of a degraded context.
    async fn consume_events(&self) {
        let inner = &self.0;
        let mut reopening =
            RetryBackoff::new(inner.degraded_interval_nanoseconds, inner.degraded_ceiling_nanoseconds, 0.0);
        let mut reopens = false;
        loop {
            let opened_at = inner.clock.now();
            let (failure, observed) = self.consume_observation().await;
            if self.lock().stopped {
                return;
            }
            let lasted = inner.clock.now() - opened_at;
            if observed || lasted >= inner.degraded_ceiling_nanoseconds {
                reopening.reset();
            }
            // One that ends as soon as it is opened again missed nothing: the heartbeat's reads
            // stand in for it, and they alone say whether the context is healthy.
            if observed || !reopens || lasted >= inner.degraded_interval_nanoseconds {
                self.degrade(failure);
            }
            reopens = true;
            let delay = reopening.next_delay();
            LOG.debug(
                "Application context observation ended; opening it again",
                &[
                    ("code", LogValue::public(failure)),
                    ("lastedMs", LogValue::public(lasted / 1_000_000)),
                    ("retryInMs", LogValue::public(delay / 1_000_000)),
                ],
            );
            self.pause(delay).await;
        }
    }

    /// One observation until it ends: why it did, and whether it brought anything.
    async fn consume_observation(&self) -> (TrailErrorCode, bool) {
        self.lock().observing = true;
        let _observing = OnDrop::new(|| self.lock().observing = false);
        let mut observed = false;
        let mut stream = match self.0.connection.observe_application_context().await {
            Ok(stream) => stream,
            Err(error) => return (error.code, observed),
        };
        loop {
            match stream.next().await {
                Some(Ok(value)) => {
                    if self.lock().stopped {
                        return (TrailErrorCode::Cancelled, observed);
                    }
                    self.apply(value, ObservationSource::Event);
                    observed = true;
                }
                Some(Err(error)) => return (error.code, observed),
                None => return (TrailErrorCode::HostTransportUnavailable, observed),
            }
        }
    }

    /// A degraded context re-reads on a delay that doubles from the degraded interval up to its
    /// ceiling: a device service that keeps failing is not hammered every 2 s. The first healthy
    /// state (a pull or an event that went well) brings the delay back to the interval.
    async fn run_heartbeat(&self) {
        let inner = &self.0;
        let mut degraded_backoff =
            RetryBackoff::new(inner.degraded_interval_nanoseconds, inner.degraded_ceiling_nanoseconds, 0.0);
        let quiet_ceiling = inner.heartbeat_interval_nanoseconds.saturating_mul(Self::QUIET_CEILING_INTERVALS);
        let mut quiet_backoff = RetryBackoff::new(inner.heartbeat_interval_nanoseconds, quiet_ceiling, 0.0);
        let heartbeat = inner.connection.application_context_heartbeat();
        loop {
            let (health, observing, stopped) = {
                let state = self.lock();
                (state.health, state.observing, state.stopped)
            };
            if stopped {
                return;
            }
            let healthy = health == ApplicationContextHealth::Healthy;
            if healthy {
                degraded_backoff.reset();
            }
            match heartbeat {
                ApplicationContextHeartbeat::Never if healthy && observing => {
                    self.pause(inner.heartbeat_interval_nanoseconds).await;
                    continue;
                }
                ApplicationContextHeartbeat::RarerWhenQuiet if healthy && observing => {
                    self.pause_while_quiet(&mut quiet_backoff).await;
                }
                _ => {
                    quiet_backoff.reset();
                    let interval =
                        if healthy { inner.heartbeat_interval_nanoseconds } else { degraded_backoff.next_delay() };
                    self.pause(interval).await;
                }
            }
            let is_recovery = {
                let state = self.lock();
                if state.stopped {
                    return;
                }
                state.health != ApplicationContextHealth::Healthy
            };
            match self.reconcile(is_recovery).await {
                Ok(value) => self.apply(value, ObservationSource::Pull),
                Err(ReconcileFailure::Cancelled) => return,
                Err(ReconcileFailure::Failed(error)) => {
                    if self.lock().stopped {
                        return;
                    }
                    self.degrade(error.code);
                }
            }
        }
    }

    /// Waits longer and longer between reads while nothing changes. A change brings the next read
    /// within an interval of itself: what the observation could miss comes along with it.
    async fn pause_while_quiet(&self, backoff: &mut RetryBackoff) {
        let clock = &self.0.clock;
        let mut due = clock.now().saturating_add(backoff.next_delay());
        loop {
            tokio::select! {
                () = clock.sleep_until(due) => return,
                () = self.0.changed.notified() => {
                    backoff.reset();
                    due = due.min(clock.now().saturating_add(backoff.next_delay()));
                }
            }
        }
    }

    async fn pause(&self, nanoseconds: u64) {
        let clock = &self.0.clock;
        clock.sleep_until(clock.now().saturating_add(nanoseconds)).await;
    }

    /// Reads the context, sharing a read already in flight.
    async fn reconcile(&self, is_recovery: bool) -> Result<ApplicationContextObservation, ReconcileFailure> {
        let result = {
            let mut state = self.lock();
            match &state.recovery {
                Some(recovery) => recovery.result.clone(),
                None => {
                    if is_recovery {
                        state.health = ApplicationContextHealth::Recovering;
                        state.metrics.recovery_count += 1;
                    }
                    state.metrics.pull_count += 1;
                    self.publish_snapshot(&state);
                    state.next_recovery += 1;
                    let id = state.next_recovery;
                    let context = self.clone();
                    let handle = tokio::spawn(async move {
                        let result = context.0.connection.reconcile_application_context().await;
                        let mut state = context.lock();
                        if state.recovery.as_ref().is_some_and(|r| r.id == id) {
                            state.recovery = None;
                        }
                        result
                    });
                    let abort = handle.abort_handle();
                    let result = handle.map(joined).boxed().shared();
                    state.recovery = Some(Recovery { id, result: result.clone(), abort });
                    result
                }
            }
        };
        result.await.map_err(|error| match error {
            Some(error) => ReconcileFailure::Failed(error),
            None => ReconcileFailure::Cancelled,
        })
    }

    fn degrade(&self, code: TrailErrorCode) {
        self.mark_degraded(&mut self.lock(), code);
    }

    fn mark_degraded(&self, state: &mut State, code: TrailErrorCode) {
        state.health = ApplicationContextHealth::PullOnly;
        state.last_failure_code = Some(code);
        self.publish_snapshot(state);
        self.0.changed.notify_one();
        self.0.relaunch_changed.notify_one();
    }

    fn apply(&self, candidate: ApplicationContextObservation, source: ObservationSource) {
        let mut state = self.lock();
        if let Some(current) = &state.observation {
            if candidate.revision() < current.revision() {
                state.metrics.ignored_observation_count += 1;
                self.publish_snapshot(&state);
                return;
            }
            if source == ObservationSource::Event {
                self.follow_relaunch(&mut state, &candidate);
            }
            let Some(current) = &state.observation else { return };
            let repeated = candidate.revision() == current.revision()
                || (candidate.generation == current.generation
                    && candidate.surface == current.surface
                    && candidate.evidence == current.evidence
                    && candidate.visible_application_ids == current.visible_application_ids
                    && candidate.home_application_id == current.home_application_id
                    && state.fixed_application_id.iter().chain(state.selections.values()).all(|selected| {
                        let running = |o: &ApplicationContextObservation| {
                            o.run_state.as_ref().and_then(|r| r.is_running(selected))
                        };
                        running(&candidate) == running(current)
                    }));
            if repeated {
                // Platform observers may repeat the same foreground assertion. A fence changes
                // only when the semantic surface changes; duplicate assertions must not make an
                // already-grounded action fail spuriously.
                state.metrics.ignored_observation_count += 1;
                if source == ObservationSource::Pull {
                    state.health = ApplicationContextHealth::Healthy;
                    state.last_failure_code = None;
                }
                self.publish_snapshot(&state);
                return;
            }
        }
        state.application_presence = Some(ApplicationPresenceReducer::reduce(
            state.selected_application_id().map(String::as_str),
            state.application_presence.as_ref(),
            &candidate,
        ));
        state.observation = Some(candidate);
        if source == ObservationSource::Event {
            state.metrics.event_count += 1;
        }
        state.health = ApplicationContextHealth::Healthy;
        state.last_failure_code = None;
        self.publish_snapshot(&state);
        self.0.changed.notify_one();
    }

    fn follow_relaunch(&self, state: &mut State, observation: &ApplicationContextObservation) {
        if let Some(relaunch) = &mut state.relaunch {
            relaunch.observe(observation);
            self.0.relaunch_changed.notify_one();
        }
    }

    fn publish_snapshot(&self, state: &State) {
        self.0.snapshot_hub.publish(|key| self.snapshot_of(state, key));
    }
}

/// The outcome of a reconciliation task: `Err(None)` when it was cancelled.
fn joined(
    result: Result<TrailResult<ApplicationContextObservation>, JoinError>,
) -> Result<ApplicationContextObservation, Option<TrailError>> {
    match result {
        Ok(outcome) => outcome.map_err(Some),
        Err(error) if error.is_cancelled() => Err(None),
        Err(error) => Err(Some(
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "Application context observation failed.")
                .detail("errorType", error.to_string()),
        )),
    }
}
