//! The daemon's crash capture: one watch per started device, the collection on disk, the exits
//! Trail asked for, and the crash an action or wait runs into.
//!
//! Every surface (CLI, MCP, Desktop) goes through here, so all see the same crashes and the same
//! `application_crashed` answer.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use futures_util::future::BoxFuture;
use tokio::sync::{Notify, oneshot, watch};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_application::ApplicationOperationReceipt;
use trail_application::InstalledApplication;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventSender, EventStream, OnDrop, SharedClock,
    TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_diagnostics::{
    CrashApplicationInfo, CrashAssembler, CrashAssemblerChange, CrashAssemblerConfiguration, CrashCompleteness,
    CrashDiscovery, CrashEvidence, CrashEvidenceProvider, CrashFrame, CrashKind, CrashPendingReason, CrashProcessRole,
    CrashReport, CrashReportSummary, CrashSystemReport, CrashWatchTarget, ExpectedExitBook, ExpectedExitToken,
    JavaScriptStackFrame,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ActionReceipt, ScrollResult, SynchronizationResult, SynchronizationTerminal};
use trail_session::{PassiveSessionAccess, SessionGenerationEvent};

use crate::daemon_crash_store::{DaemonCrashExport, DaemonCrashFilter, DaemonCrashStore};

static LOG: Logger = Logger::new(Area::Daemon, "crashes");

const LONGEST_REOPEN_BACKOFF: Duration = Duration::from_secs(30);

/// A finished action that may have killed its app: after acting it found the app gone (its
/// synchronization failed because the app was not running or not in front). A signal crash on
/// iOS keeps the process suspended while the system writes the report, so the screen reads
/// `application_not_running` before the process ends (measured on iOS 27.2). Other failures
/// (stream restart, stale session, a read error) do not wait.
pub trait DaemonCrashGuardedOutcome {
    fn lost_sight_of_application(&self) -> bool {
        false
    }
}

impl DaemonCrashGuardedOutcome for () {}
impl DaemonCrashGuardedOutcome for ScrollResult {}
impl DaemonCrashGuardedOutcome for ApplicationOperationReceipt {}

impl DaemonCrashGuardedOutcome for SynchronizationResult {
    fn lost_sight_of_application(&self) -> bool {
        self.terminal == SynchronizationTerminal::Failed
            && matches!(
                self.failure_code,
                Some(TrailErrorCode::ApplicationNotRunning | TrailErrorCode::ApplicationNotForeground)
            )
    }
}

impl DaemonCrashGuardedOutcome for ActionReceipt {
    fn lost_sight_of_application(&self) -> bool {
        self.synchronization.as_ref().is_some_and(|sync| sync.lost_sight_of_application())
    }
}

/// The installed apps of a device.
pub type CrashApplicationsLookup = Arc<dyn Fn(DeviceId) -> BoxFuture<'static, Vec<InstalledApplication>> + Send + Sync>;
/// The Session generations of a device (the Runtime's `session_generations`): creates nothing.
pub type CrashGenerationsSource = Arc<dyn Fn(DeviceId) -> EventStream<SessionGenerationEvent> + Send + Sync>;
pub type DaemonCrashEvidenceProvider = Arc<dyn CrashEvidenceProvider<PassiveSessionAccess>>;

type Now = Arc<dyn Fn() -> SystemTime + Send + Sync>;

struct Notice {
    crash_id: String,
    application_id: Option<String>,
    /// The host's clock when the crash was known: expiry never compares against a device's
    /// clock (Android stamps reports in its own time).
    noticed_at: SystemTime,
}

struct Death {
    pid: i32,
    application_id: Option<String>,
    /// When the process ended (the host's clock at the platform's notice), not when the
    /// evidence was read: the iOS watcher sends the same end twice, 0.3 s apart.
    ended_at: SystemTime,
    /// An end the watcher saw on a process it armed as a user app (iOS `ProcessEnded`): with no
    /// app read, it may still be the action's. Android reports every process, so an unknown
    /// app there never counts.
    may_be_any_user_app: bool,
}

struct Watch {
    assembler: CrashAssembler,
    stop: CancellationToken,
    /// Wakes the deadline timer when evidence may have brought an earlier deadline.
    rearm: Arc<Notify>,
    /// Live crashes of user apps no action has answered with yet (crash between commands).
    notices: Vec<Notice>,
    /// Processes that ended lately, crash or not, stamped with the host's clock: what tells an
    /// action that finished whether its app died meanwhile.
    deaths: Vec<Death>,
    /// When each app's process last started: a crash older than its app's latest start is
    /// no longer what an action meets.
    last_starts: HashMap<String, SystemTime>,
    /// The installed apps' versions, kept so a crash is born with its app's version: read when
    /// the watch opens and again once per opening of a user app (a reinstall starts it).
    installed_versions: HashMap<String, CrashApplicationInfo>,
    /// The apps the platform ships (Android's non-third-party packages, iOS's non-User apps):
    /// their crashes are the system's, never what a user-app action meets.
    system_applications: HashSet<String>,
    /// When those versions were last asked for: Android starts system processes often, and a
    /// read is a few adb calls.
    versions_asked_at: Option<SystemTime>,
    /// User apps running now whose version was already read for this run: a process of the
    /// same app starting again before it ends reads nothing.
    version_read_for_run: HashSet<String>,
    /// Where the installed apps come from while a Session generation lives (passive watch only):
    /// read through that generation's access, never by opening a Session. None: `applications`.
    generation_applications: Option<CrashApplicationsLookup>,
}

struct CrashWaiter {
    device_id: DeviceId,
    /// None: a crash of any user app.
    application_id: Option<String>,
    after: SystemTime,
    answer: oneshot::Sender<CrashReport>,
}

struct SettleWaiter {
    crash_id: String,
    answer: oneshot::Sender<()>,
}

#[derive(Default)]
struct State {
    watches: HashMap<DeviceId, Watch>,
    crash_waiters: HashMap<u64, CrashWaiter>,
    settle_waiters: HashMap<u64, SettleWaiter>,
    observers: Vec<EventSender<CrashAssemblerChange>>,
    expiry: Option<CancellationToken>,
    next_waiter_id: u64,
}

impl State {
    fn waiter_id(&mut self) -> u64 {
        self.next_waiter_id += 1;
        self.next_waiter_id
    }
}

struct Inner {
    store: DaemonCrashStore,
    providers: HashMap<DeviceNamespace, DaemonCrashEvidenceProvider>,
    applications: CrashApplicationsLookup,
    generations: Option<CrashGenerationsSource>,
    configuration: CrashAssemblerConfiguration,
    now: Now,
    /// Times the deadline timer, the reopen of a watch outside a Session and the expiry.
    host_clock: SharedClock,
    /// Times the graces after an action, the wait of a read for its report and the reopen of a
    /// generation's watch.
    grace_clock: SharedClock,
    /// Evidence handled so far, history included, and whether the monitor shut down.
    ingested: watch::Sender<(u64, bool)>,
    state: Mutex<State>,
}

pub struct DaemonCrashMonitor {
    inner: Arc<Inner>,
}

impl Drop for DaemonCrashMonitor {
    fn drop(&mut self) {
        self.shutdown();
    }
}

impl DaemonCrashMonitor {
    /// The longest the deadline timer sleeps: only housekeeping (forgetting old state, which no
    /// observer sees) runs on it. Every deadline that changes what an observer sees has its own
    /// wake-up (`CrashAssembler::next_deadline`).
    pub const HOUSEKEEPING_INTERVAL: Duration = Duration::from_secs(30);
    /// The shortest sleep, so a deadline already past (or a host clock that jumped) cannot spin.
    pub const MINIMUM_TIMER_SLEEP: Duration = Duration::from_millis(20);
    /// An action that failed on its own still answers with the crash if it lands this soon: the
    /// screen often notices the app is gone before the host's exit notice is read.
    pub const ERROR_GRACE: Duration = Duration::from_millis(500);
    /// An action that finished while its app's process ended waits this long for the crash
    /// evidence before answering: a signal crash has no log line, and its report lands 0.7–1.6 s
    /// after the death (measured on iOS 26.2/27.2 and Android 16). Past it, the crash fails the
    /// next action instead, as before.
    pub const DEATH_GRACE: Duration = Duration::from_secs(2);
    /// How long a process end is remembered for the actions in flight.
    pub const DEATH_MEMORY: Duration = Duration::from_secs(60);
    pub const MAXIMUM_READ_WAIT: Duration = Duration::from_secs(30);
    pub const MAXIMUM_DETAIL_MESSAGE_BYTES: usize = 512;
    /// A crash nobody heard about stops failing the next action after this long.
    pub const NOTICE_LIFETIME: Duration = Duration::from_secs(300);
    /// How often crashes older than the retention are deleted while the daemon runs.
    pub const EXPIRY_INTERVAL: Duration = Duration::from_secs(3_600);
    /// At most one read of the installed versions per this long per device.
    pub const VERSION_REFRESH_INTERVAL: Duration = Duration::from_secs(10);

    pub fn new(
        store: DaemonCrashStore,
        providers: Vec<DaemonCrashEvidenceProvider>,
        applications: CrashApplicationsLookup,
    ) -> Self {
        Self::with(
            store,
            providers,
            applications,
            CrashAssemblerConfiguration::default(),
            SystemTime::now,
            Arc::new(ContinuousRuntimeClock),
            None,
        )
    }

    #[allow(clippy::too_many_arguments)] // Every collaborator is injected.
    pub fn with(
        store: DaemonCrashStore,
        providers: Vec<DaemonCrashEvidenceProvider>,
        applications: CrashApplicationsLookup,
        configuration: CrashAssemblerConfiguration,
        now: impl Fn() -> SystemTime + Send + Sync + 'static,
        grace_clock: SharedClock,
        generations: Option<CrashGenerationsSource>,
    ) -> Self {
        let providers = providers.into_iter().map(|provider| (provider.namespace(), provider)).collect();
        Self {
            inner: Arc::new(Inner {
                store,
                providers,
                applications,
                generations,
                configuration,
                now: Arc::new(now),
                host_clock: Arc::new(ContinuousRuntimeClock),
                grace_clock,
                ingested: watch::Sender::new((0, false)),
                state: Mutex::default(),
            }),
        }
    }

    // Device lifecycle

    /// Watches exactly `devices` (the started devices this daemon owns): a watch starts, reading
    /// the device's history, when one joins and stops when one leaves.
    pub fn watch_only(&self, devices: &HashSet<DeviceId>) {
        for device_id in devices {
            self.watch(device_id);
        }
        let leaving: Vec<DeviceId> =
            self.inner.state().watches.keys().filter(|id| !devices.contains(*id)).cloned().collect();
        for device_id in leaving {
            self.unwatch(&device_id);
        }
    }

    pub fn watch(&self, device_id: &DeviceId) {
        let inner = &self.inner;
        let mut state = inner.state();
        if state.watches.contains_key(device_id) {
            return;
        }
        let Some(provider) = inner.providers.get(&device_id.namespace()).cloned() else {
            LOG.debug("No crash watcher for this platform", &[("device", LogValue::public(device_id.clone()))]);
            return;
        };
        let known = inner.store.known_system_report_ids(device_id);
        let assembler =
            CrashAssembler::new(device_id.clone(), inner.configuration, known, Arc::new(DaemonCrashStore::make_id));
        // A physical device: follow the Runtime's generations. No Session of our own, no lease.
        let events = if provider.requires_session() {
            let Some(generations) = &inner.generations else {
                LOG.debug(
                    "No Session generations for a crash watcher that needs them",
                    &[("device", LogValue::public(device_id.clone()))],
                );
                return;
            };
            Some(generations(device_id.clone()))
        } else {
            None
        };
        let stop = CancellationToken::new();
        state.watches.insert(
            device_id.clone(),
            Watch {
                assembler,
                stop: stop.clone(),
                rearm: Arc::new(Notify::new()),
                notices: Vec::new(),
                deaths: Vec::new(),
                last_starts: HashMap::new(),
                installed_versions: HashMap::new(),
                system_applications: HashSet::new(),
                versions_asked_at: None,
                version_read_for_run: HashSet::new(),
                generation_applications: None,
            },
        );
        let inner = inner.clone();
        let device_id = device_id.clone();
        match events {
            Some(events) => {
                tokio::spawn(inner.follow(events, device_id, provider, stop));
            }
            None => {
                tokio::spawn(inner.run(device_id, provider, stop));
            }
        }
    }

    pub fn unwatch(&self, device_id: &DeviceId) {
        let mut state = self.inner.state();
        let Some(watch) = state.watches.remove(device_id) else { return };
        watch.stop.cancel();
        // Dropping a waiter's sender answers it with no crash.
        state.crash_waiters.retain(|_, waiter| waiter.device_id != *device_id);
    }

    pub fn shutdown(&self) {
        let devices: Vec<DeviceId> = {
            let state = self.inner.state();
            if let Some(expiry) = &state.expiry {
                expiry.cancel();
            }
            state.watches.keys().cloned().collect()
        };
        for device_id in devices {
            self.unwatch(&device_id);
        }
        let mut state = self.inner.state();
        for observer in state.observers.drain(..) {
            observer.finish();
        }
        state.settle_waiters.clear();
        drop(state);
        self.inner.ingested.send_modify(|ingested| ingested.1 = true);
    }

    /// Returns once `count` pieces of evidence have been handled (the one a test sent last is taken
    /// in), so a test acts after the monitor knows, with no sleep to guess it.
    pub async fn wait_until_ingested(&self, count: u64) {
        let mut ingested = self.inner.ingested.subscribe();
        // The sender lives as long as `self`, so the wait cannot fail.
        if ingested.wait_for(|(handled, shut_down)| *shut_down || *handled >= count).await.is_err() {
            LOG.debug("Crash monitor gone while a caller waited for evidence", &[]);
        }
    }

    pub fn ingested_evidence_count(&self) -> u64 {
        self.inner.ingested.borrow().0
    }

    // Retention

    /// Deletes the expired crashes now and then every `EXPIRY_INTERVAL`. Idempotent.
    pub fn start_expiry(&self) {
        let stop = CancellationToken::new();
        {
            let mut state = self.inner.state();
            if state.expiry.is_some() {
                return;
            }
            state.expiry = Some(stop.clone());
        }
        self.inner.expire_old_crashes();
        let inner = self.inner.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    () = stop.cancelled() => return,
                    () = inner.host_clock.sleep_for(Self::EXPIRY_INTERVAL) => inner.expire_old_crashes(),
                }
            }
        });
    }

    pub fn expire_old_crashes(&self) {
        self.inner.expire_old_crashes();
    }

    // Evidence

    pub fn ingest(&self, evidence: CrashEvidence, device_id: &DeviceId) {
        self.inner.ingest(evidence, device_id);
    }

    /// How long the deadline timer sleeps from now: until the assembler's next deadline, never
    /// past the housekeeping interval and never below `MINIMUM_TIMER_SLEEP`.
    pub fn timer_sleep(&self, device_id: &DeviceId) -> Duration {
        self.inner.timer_sleep(device_id)
    }

    pub fn tick(&self, device_id: &DeviceId) {
        self.inner.tick(device_id);
    }

    /// Every crash as it is created or changes (the device observation stream's `devices.crash`).
    pub fn observe(&self) -> EventStream<CrashAssemblerChange> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let mut state = self.inner.state();
        state.observers.retain(|observer| !observer.is_terminated());
        state.observers.push(sender);
        stream
    }

    // Expected exits

    /// Before Trail ends an app itself. None app = every app of the device (selected app unknown,
    /// device-wide operation).
    pub fn begin_expected_exit(&self, device_id: &DeviceId, application_id: Option<&str>) -> Option<ExpectedExitToken> {
        let now = (self.inner.now)();
        let mut state = self.inner.state();
        let watch = state.watches.get_mut(device_id)?;
        Some(watch.assembler.begin_expected_exit(application_id.map(str::to_owned), now))
    }

    pub fn settle_expected_exit(&self, device_id: &DeviceId, token: Option<ExpectedExitToken>) {
        let Some(token) = token else { return };
        let now = (self.inner.now)();
        if let Some(watch) = self.inner.state().watches.get_mut(device_id) {
            watch.assembler.settle_expected_exit(token, now, ExpectedExitBook::DEFAULT_GRACE);
        }
    }

    /// Runs an operation that ends apps on purpose with its exits marked expected.
    pub async fn expecting_exit<T>(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        let token = self.begin_expected_exit(device_id, application_id);
        // Settled however the operation ends, abandonment included.
        let _settle = OnDrop::new(|| self.settle_expected_exit(device_id, token));
        operation.await
    }

    /// `operation` with every exit of the device expected, when there is a monitor.
    pub async fn expecting_device_exit<T>(
        monitor: Option<&Self>,
        device_id: &DeviceId,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        match monitor {
            Some(monitor) => monitor.expecting_exit(device_id, None, operation).await,
            None => operation.await,
        }
    }

    // Actions and waits meet the crash

    /// Whether a crash of `application_id` concerns an action scoped to `scope` (None: any user
    /// app). A crash whose app is unknown (no bundle read) may be the scoped app's, so it concerns
    /// it.
    pub fn concerns(application_id: Option<&str>, scope: Option<&str>) -> bool {
        match (scope, application_id) {
            (Some(scope), Some(application_id)) => application_id == scope,
            _ => true,
        }
    }

    /// Runs an action or wait against the device's crashes: a live crash of its app during it ends
    /// it at once with `application_crashed`; one that happened since the last action (≤ 5 min
    /// ago) and that no action answered with yet fails the next one before it runs.
    ///
    /// The caller supplies the action's app or the client's selection. None covers any user app.
    /// The operation is dropped when the crash answers first.
    pub async fn guard_action<T: DaemonCrashGuardedOutcome>(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        reopens_application: bool,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        let inner = &self.inner;
        if !inner.state().watches.contains_key(device_id) {
            return operation.await;
        }
        let scope = application_id;
        // An action that brings the app back (activate) is the answer to its earlier crash, like a
        // launch: the crash is past news, not a reason to refuse.
        if let Some(notice) = inner.take_notice(device_id, scope)
            && !reopens_application
            && let Some(report) = inner.report_or_none(&notice.crash_id)
        {
            return Err(Self::crashed_error(&report, true));
        }
        let start = (inner.now)();
        let crash = self.next_crash(device_id, scope, start);
        tokio::pin!(crash, operation);
        let mut no_crash = false;
        // Set once the operation ended and only the crash evidence is awaited.
        let mut ended: Option<TrailResult<T>> = None;
        let mut grace: Option<BoxFuture<'_, ()>> = None;
        loop {
            tokio::select! {
                biased;
                report = &mut crash, if !no_crash => match report {
                    Some(report) => {
                        inner.delivered(&report.id, device_id);
                        return Err(Self::crashed_error(&report, report.occurred_at < start));
                    }
                    None => no_crash = true,
                },
                outcome = &mut operation, if grace.is_none() => match outcome {
                    // Its app died while it ran, or it lost sight of the app after acting (a
                    // signal crash leaves no log line, so the crash is not known yet): the
                    // evidence decides, within the grace. Without evidence the value is returned
                    // as is.
                    Ok(value) => {
                        if inner.died(device_id, scope, start)
                            || (value.lost_sight_of_application() && !inner.was_down(device_id, scope, start))
                        {
                            ended = Some(Ok(value));
                            grace = Some(inner.grace_clock.sleep_for(Self::DEATH_GRACE));
                        } else {
                            return Ok(value);
                        }
                    }
                    Err(error) => {
                        ended = Some(Err(error));
                        grace = Some(inner.grace_clock.sleep_for(Self::ERROR_GRACE));
                    }
                },
                () = async { match grace.as_mut() { Some(grace) => grace.await, None => std::future::pending().await } } => {
                    if let Some(outcome) = ended.take() {
                        return outcome;
                    }
                }
            }
        }
    }

    /// The next live crash of a user app (of `application_id` when given) on the device at or
    /// after `after`; None when the device stops being watched.
    pub async fn next_crash(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        after: SystemTime,
    ) -> Option<CrashReport> {
        let (answer, answered) = oneshot::channel();
        let id = {
            let mut state = self.inner.state();
            let watch = state.watches.get(device_id)?;
            // A crash that landed between the request starting and this wait registering.
            let landed = watch.notices.iter().find(|notice| {
                notice.noticed_at >= after && Self::concerns(notice.application_id.as_deref(), application_id)
            });
            if let Some(report) = landed.and_then(|notice| self.inner.report_or_none(&notice.crash_id)) {
                return Some(report);
            }
            let id = state.waiter_id();
            state.crash_waiters.insert(
                id,
                CrashWaiter {
                    device_id: device_id.clone(),
                    application_id: application_id.map(str::to_owned),
                    after,
                    answer,
                },
            );
            id
        };
        let _leave = OnDrop::new(|| {
            self.inner.state().crash_waiters.remove(&id);
        });
        answered.await.ok()
    }

    pub fn crashed_error(report: &CrashReport, before_request: bool) -> TrailError {
        let summary = CrashReportSummary::new(report);
        // An ANR is the system saying the app does not respond: the app did not die.
        let not_responding = report.kind == CrashKind::Anr;
        let (code, message) = if not_responding {
            (
                TrailErrorCode::ApplicationNotResponding,
                format!("The application is not responding: {}", summary.headline()),
            )
        } else {
            (TrailErrorCode::ApplicationCrashed, format!("The application crashed: {}", summary.headline()))
        };
        let mut error = TrailError::new(code, message)
            .retryable(false)
            .detail("crashId", &report.id)
            .detail("deviceId", report.device_id.as_str())
            .detail("crashKind", report.kind.as_str())
            .detail("crashCompleteness", report.completeness.as_str())
            .detail("crashOccurredAt", trail_diagnostics::dates::format(report.occurred_at))
            .detail("crashOccurredBeforeRequest", if before_request { "true" } else { "false" });
        if let Some(application_id) = &report.application_id {
            error = error.detail("applicationId", application_id);
        }
        if let Some(pid) = report.pid {
            error = error.detail("processId", pid.to_string());
        }
        if let Some(reason) = report.pending_reason {
            error = error.detail("crashPendingReason", reason.as_str());
        }
        if let Some(message) = &report.message {
            error =
                error.detail("crashMessage", CrashReportSummary::prefix(message, Self::MAXIMUM_DETAIL_MESSAGE_BYTES));
        }
        // A JS fatal's own frame is the JS one; the native thread is React Native reporting it.
        let javascript = report
            .javascript_frames
            .as_deref()
            .filter(|_| report.kind == CrashKind::JsFatal)
            .and_then(|frames| frames.iter().find(|frame| !frame.is_internal).or_else(|| frames.first()));
        if let Some(frame) = javascript {
            error = error.detail("crashTopFrame", Self::describe_javascript(frame));
        } else if let Some(frame) =
            summary.frames.iter().find(|frame| frame.has_source_location()).or_else(|| summary.frames.first())
        {
            error = error.detail("crashTopFrame", Self::describe(frame));
        }
        error
    }

    /// `RenderBomb (index.bundle:1:1375906)`; a Release bundle prints no url:
    /// `RenderBomb (1:1375906)`.
    pub fn describe_javascript(frame: &JavaScriptStackFrame) -> String {
        let name = frame.function_name.as_deref().unwrap_or("anonymous");
        let position: Vec<String> = [frame.line, frame.column].into_iter().flatten().map(|n| n.to_string()).collect();
        let position = position.join(":");
        let location: Vec<&str> =
            [frame.url.as_deref(), Some(position.as_str()).filter(|p| !p.is_empty())].into_iter().flatten().collect();
        let location = location.join(":");
        if location.is_empty() { name.to_owned() } else { format!("{name} ({location})") }
    }

    /// `symbol (file:line)`, or what the frame has.
    pub fn describe(frame: &CrashFrame) -> String {
        let name = frame
            .symbol
            .clone()
            .or_else(|| frame.image.clone())
            .or_else(|| frame.raw.clone())
            .unwrap_or_else(|| format!("#{}", frame.index));
        let Some(file) = &frame.file else { return name };
        match frame.line {
            Some(line) => format!("{name} ({file}:{line})"),
            None => format!("{name} ({file})"),
        }
    }

    // Reading the collection

    pub fn reports(&self, filter: &DaemonCrashFilter) -> Vec<CrashReport> {
        self.inner.store.reports(filter)
    }

    /// One crash by id or unique prefix. `wait`: give a provisional crash up to this long (≤ 30 s)
    /// to become complete; what there is at the deadline comes back, its completeness saying which.
    pub async fn report(&self, reference: &str, wait: Option<Duration>) -> TrailResult<CrashReport> {
        let inner = &self.inner;
        let crash_id = inner.store.resolve(reference)?;
        let (id, settled, report, wait) = {
            let mut state = inner.state();
            let Some(report) = inner.store.report(&crash_id)? else {
                return Err(TrailError::new(TrailErrorCode::InvalidArgument, "No crash has this id.")
                    .detail("crashId", reference));
            };
            let waiting = report.completeness == CrashCompleteness::Provisional
                && report.pending_reason == Some(CrashPendingReason::AwaitingSystemReport);
            let Some(wait) = wait.filter(|_| waiting) else { return Ok(report) };
            let (answer, settled) = oneshot::channel();
            let id = state.waiter_id();
            state.settle_waiters.insert(id, SettleWaiter { crash_id: crash_id.clone(), answer });
            (id, settled, report, wait)
        };
        {
            let _leave = OnDrop::new(|| {
                inner.state().settle_waiters.remove(&id);
            });
            tokio::select! {
                // Settled, or the monitor shut down (the sender dropped).
                _ = settled => {}
                () = inner.grace_clock.sleep_for(wait.min(Self::MAXIMUM_READ_WAIT)) => {}
            }
        }
        Ok(inner.store.report(&crash_id)?.unwrap_or(report))
    }

    pub fn folder(&self, crash_id: &str) -> PathBuf {
        self.inner.store.folder(crash_id)
    }

    pub fn export(&self, reference: &str, directory: &str) -> TrailResult<DaemonCrashExport> {
        let crash_id = self.inner.store.resolve(reference)?;
        self.inner.store.export(&crash_id, directory)
    }

    /// Deletes crashes; one still tracked stops changing, so nothing writes it back.
    /// `references`: full ids or unique prefixes (any case), as the CLI accepts.
    pub fn delete(&self, references: &[String]) -> TrailResult<Vec<String>> {
        let ids =
            references.iter().map(|reference| self.inner.store.resolve(reference)).collect::<TrailResult<Vec<_>>>()?;
        let deleted = self.inner.store.delete(&ids)?;
        Ok(self.inner.forget(deleted))
    }

    pub fn delete_matching(&self, filter: &DaemonCrashFilter) -> TrailResult<Vec<String>> {
        let deleted = self.inner.store.delete_matching(filter)?;
        Ok(self.inner.forget(deleted))
    }
}

fn concerns(application_id: Option<&str>, scope: Option<&str>) -> bool {
    DaemonCrashMonitor::concerns(application_id, scope)
}

/// Whether the crash's app started again after it: the crash is past news then.
fn relaunched(report: &CrashReport, last_starts: &HashMap<String, SystemTime>) -> bool {
    report
        .application_id
        .as_ref()
        .and_then(|application_id| last_starts.get(application_id))
        .is_some_and(|started| *started > report.occurred_at)
}

fn older_than(now: SystemTime, date: SystemTime, age: Duration) -> bool {
    date.checked_add(age).is_some_and(|limit| now > limit)
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Opens the watch, reads the history, then consumes evidence until the watch ends; reopens
    /// with backoff while the device is still watched.
    async fn run(self: Arc<Self>, device_id: DeviceId, provider: DaemonCrashEvidenceProvider, stop: CancellationToken) {
        let mut backoff = Duration::from_secs(1);
        while !stop.is_cancelled() {
            let applications = tokio::select! {
                () = stop.cancelled() => return,
                applications = (self.applications)(device_id.clone()) => applications,
            };
            self.remember(&applications, &device_id);
            let target = CrashWatchTarget::new(device_id.clone(), applications, None);
            let mut opened = false;
            let ended = self.consume(&device_id, &provider, &target, &stop, &mut || opened = true).await;
            if opened {
                backoff = Duration::from_secs(1);
            }
            if let Err(error) = ended {
                LOG.debug(
                    "Crash watch ended; reopening",
                    &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
                );
            }
            tokio::select! {
                () = stop.cancelled() => return,
                () = self.host_clock.sleep_for(backoff) => {}
            }
            backoff = (backoff * 2).min(LONGEST_REOPEN_BACKOFF);
        }
    }

    /// One watch per Session generation: `Ready` opens it through the generation's passive
    /// access, `Ending` closes it before the Session's teardown. A watch that does not open, or
    /// that breaks, is opened again until the generation ends; the history catches up.
    async fn follow(
        self: Arc<Self>,
        mut events: EventStream<SessionGenerationEvent>,
        device_id: DeviceId,
        provider: DaemonCrashEvidenceProvider,
        stop: CancellationToken,
    ) {
        let mut current: Option<(String, u64, CancellationToken, JoinHandle<()>)> = None;
        loop {
            let event = tokio::select! {
                () = stop.cancelled() => break,
                event = events.next() => event,
            };
            let Some(event) = event else { break };
            match event {
                SessionGenerationEvent::Ready(access) => {
                    if let Some((_, _, previous, task)) = current.take() {
                        stopped(previous, task).await;
                    }
                    let session_id = access.session_id().to_owned();
                    let generation = access.generation();
                    let ends = stop.child_token();
                    let task = tokio::spawn(self.clone().watch_generation(
                        access,
                        device_id.clone(),
                        provider.clone(),
                        ends.clone(),
                    ));
                    current = Some((session_id, generation, ends, task));
                }
                SessionGenerationEvent::Ending { session_id, generation } => {
                    let ending =
                        current.as_ref().is_some_and(|active| active.0 == session_id && active.1 == generation);
                    if !ending {
                        continue;
                    }
                    if let Some((_, _, ends, task)) = current.take() {
                        stopped(ends, task).await;
                    }
                    self.forget_generation_applications(&device_id, &stop);
                }
            }
        }
        // The Runtime closed the stream, or this watch was stopped.
        if let Some((_, _, ends, task)) = current.take() {
            stopped(ends, task).await;
        }
        self.forget_generation_applications(&device_id, &stop);
    }

    /// A stopped watch leaves the device's state to whoever watches it next.
    fn forget_generation_applications(&self, device_id: &DeviceId, stop: &CancellationToken) {
        if stop.is_cancelled() {
            return;
        }
        if let Some(watch) = self.state().watches.get_mut(device_id) {
            watch.generation_applications = None;
        }
    }

    async fn watch_generation(
        self: Arc<Self>,
        access: PassiveSessionAccess,
        device_id: DeviceId,
        provider: DaemonCrashEvidenceProvider,
        stop: CancellationToken,
    ) {
        let lookup: CrashApplicationsLookup = {
            let provider = provider.clone();
            let access = access.clone();
            Arc::new(move |device_id| {
                let provider = provider.clone();
                let probe = CrashWatchTarget::new(device_id, Vec::new(), Some(access.clone()));
                Box::pin(async move {
                    match provider.installed_applications(&probe).await {
                        Ok(applications) => applications,
                        Err(error) => {
                            LOG.debug(
                                "Crash capture has no application list",
                                &[
                                    ("device", LogValue::public(probe.device_id.clone())),
                                    ("error", LogValue::error(&error)),
                                ],
                            );
                            Vec::new()
                        }
                    }
                })
            })
        };
        if let Some(watch) = self.state().watches.get_mut(&device_id) {
            watch.generation_applications = Some(lookup.clone());
        }
        let installed = tokio::select! {
            () = stop.cancelled() => return,
            installed = lookup(device_id.clone()) => installed,
        };
        self.remember(&installed, &device_id);
        let generation = access.generation();
        let target = CrashWatchTarget::new(device_id.clone(), installed, Some(access));
        let mut backoff = Duration::from_secs(1);
        while !stop.is_cancelled() {
            let mut opened_at = None;
            let ended = self
                .consume(&device_id, &provider, &target, &stop, &mut || opened_at = Some(self.grace_clock.now()))
                .await;
            if let Err(error) = ended {
                LOG.debug(
                    "Crash watch of a Session generation ended",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("generation", LogValue::public(generation)),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
            // Only a watch that held starts the backoff over: one that opens and breaks at once is
            // as good as one that does not open.
            let held = opened_at.map(|at| Duration::from_nanos(self.grace_clock.now().saturating_sub(at)));
            if held.is_some_and(|held| held >= LONGEST_REOPEN_BACKOFF) {
                backoff = Duration::from_secs(1);
            }
            tokio::select! {
                // The generation is ending, or the device is no longer watched.
                () = stop.cancelled() => return,
                () = self.grace_clock.sleep_for(backoff) => {}
            }
            backoff = (backoff * 2).min(LONGEST_REOPEN_BACKOFF);
        }
    }

    /// Opens the watch of `target`, reads the history and consumes evidence until the watch ends
    /// (its stream finishes, it fails or it is stopped).
    async fn consume(
        self: &Arc<Self>,
        device_id: &DeviceId,
        provider: &DaemonCrashEvidenceProvider,
        target: &CrashWatchTarget<PassiveSessionAccess>,
        stop: &CancellationToken,
        opened: &mut (dyn FnMut() + Send),
    ) -> TrailResult<()> {
        // Live first, then history: a report landing in between is read twice and the
        // assembler keeps one (dedup by system report id).
        let subscription = tokio::select! {
            () = stop.cancelled() => return Ok(()),
            subscription = provider.watch(target) => subscription?,
        };
        opened();
        let (mut events, close) = subscription.into_parts();
        let ended = async {
            let Some(rearm) = self.state().watches.get(device_id).map(|watch| watch.rearm.clone()) else {
                return Ok(());
            };
            tokio::select! {
                () = stop.cancelled() => return Ok(()),
                history = provider.history(target) => match history {
                    Ok(reports) => {
                        for report in reports {
                            self.ingest_for(
                                CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::History),
                                device_id,
                                stop,
                            );
                        }
                    }
                    Err(error) => LOG.debug(
                        "Crash history unreadable",
                        &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
                    ),
                },
            }
            loop {
                tokio::select! {
                    () = stop.cancelled() => return Ok(()),
                    event = events.next() => match event {
                        Some(Ok(evidence)) => self.ingest_for(evidence, device_id, stop),
                        Some(Err(error)) => return Err(error),
                        None => return Ok(()),
                    },
                    // Re-armed: the next turn computes the sleep again.
                    () = rearm.notified() => {}
                    () = self.host_clock.sleep_for(self.timer_sleep(device_id)) => self.tick(device_id),
                }
            }
        }
        .await;
        close().await;
        ended
    }

    /// Evidence of a watch that may have been stopped since it was sent.
    fn ingest_for(self: &Arc<Self>, evidence: CrashEvidence, device_id: &DeviceId, stop: &CancellationToken) {
        if !stop.is_cancelled() {
            self.ingest(evidence, device_id);
        }
    }

    /// The oldest a crash may have happened and still be in the collection.
    fn retention_cutoff(&self) -> SystemTime {
        (self.now)().checked_sub(DaemonCrashStore::RETENTION).unwrap_or(SystemTime::UNIX_EPOCH)
    }

    fn expire_old_crashes(&self) {
        match self.store.expire(self.retention_cutoff()) {
            Ok(expired) => {
                let count = self.forget(expired).len();
                if count > 0 {
                    LOG.debug("Expired crashes deleted", &[("count", LogValue::public(count))]);
                }
            }
            Err(error) => {
                LOG.debug("Crash expiry failed", &[("error.type", LogValue::public(error.code.as_str()))]);
            }
        }
    }

    fn timer_sleep(&self, device_id: &DeviceId) -> Duration {
        let mut wait = DaemonCrashMonitor::HOUSEKEEPING_INTERVAL;
        let deadline = self.state().watches.get(device_id).and_then(|watch| watch.assembler.next_deadline());
        if let Some(deadline) = deadline {
            wait = wait.min(deadline.duration_since((self.now)()).unwrap_or(Duration::ZERO));
        }
        wait.max(DaemonCrashMonitor::MINIMUM_TIMER_SLEEP)
    }

    fn tick(&self, device_id: &DeviceId) {
        let mut state = self.state();
        let Some(watch) = state.watches.get_mut(device_id) else { return };
        let now = (self.now)();
        let changes = watch.assembler.tick(now);
        for exit in watch.assembler.drain_dropped_exits() {
            LOG.debug(
                "Process exit without crash evidence dropped",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("pid", LogValue::public(exit.pid)),
                    ("app", LogValue::hash(exit.application_id.as_deref().unwrap_or("-"))),
                ],
            );
        }
        watch.notices.retain(|notice| !older_than(now, notice.noticed_at, DaemonCrashMonitor::NOTICE_LIFETIME));
        for change in changes {
            self.persist(change.report());
            publish(&mut state, &change, device_id);
        }
    }

    fn persist(&self, report: &CrashReport) {
        if let Err(error) = self.store.write(report) {
            LOG.debug(
                "Crash not written",
                &[("crash", LogValue::id(&report.id)), ("error.type", LogValue::public(error.code.as_str()))],
            );
        }
    }

    fn remember(&self, applications: &[InstalledApplication], device_id: &DeviceId) {
        let mut state = self.state();
        let Some(watch) = state.watches.get_mut(device_id) else { return };
        watch.installed_versions = applications
            .iter()
            .filter(|application| application.version.is_some() || application.build.is_some())
            .map(|application| {
                let info = CrashApplicationInfo::new(application.version.clone(), application.build.clone());
                (application.application_id.clone(), info)
            })
            .collect();
        watch.system_applications = applications
            .iter()
            .filter(|application| application.is_system)
            .map(|application| application.application_id.clone())
            .collect();
    }

    /// The installed apps of `device_id`: through the live Session generation's passive access
    /// when the watch follows one, else the daemon's lookup (which opens a Session for a platform
    /// that needs none, never for one that requires it).
    async fn lookup_applications(&self, device_id: DeviceId) -> Vec<InstalledApplication> {
        let generation = {
            let state = self.state();
            let Some(watch) = state.watches.get(&device_id) else { return Vec::new() };
            watch.generation_applications.clone()
        };
        if let Some(generation) = generation {
            return generation(device_id).await;
        }
        if self.providers.get(&device_id.namespace()).is_some_and(|provider| provider.requires_session()) {
            return Vec::new();
        }
        (self.applications)(device_id).await
    }

    fn ingest(self: &Arc<Self>, evidence: CrashEvidence, device_id: &DeviceId) {
        self.apply_evidence(evidence, device_id);
        self.ingested.send_modify(|ingested| ingested.0 += 1);
    }

    fn apply_evidence(self: &Arc<Self>, evidence: CrashEvidence, device_id: &DeviceId) {
        let mut state = self.state();
        let Some(watch) = state.watches.get_mut(device_id) else { return };
        // Evidence may bring an earlier deadline (an exit waiting for its report): the timer
        // recomputes its sleep.
        watch.rearm.notify_one();
        let system_report: Option<CrashSystemReport> = match &evidence {
            CrashEvidence::SystemReport(report, discovery) => {
                // A system report older than the retention would enter only to be deleted at the
                // next expiry: history skips it.
                if *discovery == CrashDiscovery::History && report.occurred_at < self.retention_cutoff() {
                    return;
                }
                Some(report.as_ref().clone())
            }
            _ => None,
        };
        if let Some(report) = &system_report
            && (watch.assembler.belongs_to_forgotten(report) || watch.assembler.is_expected_exit(report))
        {
            // A late report of a crash the user deleted, or of an exit Trail asked for:
            // remembered so history never revives it.
            let ids = HashSet::from([report.system_report_id.clone()]);
            if let Err(error) = self.store.forget(&ids, device_id) {
                LOG.debug(
                    "Forgotten crash report not remembered",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("error.type", LogValue::public(error.code.as_str())),
                    ],
                );
            }
        }
        match &evidence {
            CrashEvidence::ProcessEnded(exit) | CrashEvidence::ProcessExited(exit) => {
                let now = (self.now)();
                watch.deaths.retain(|death| !older_than(now, death.ended_at, DaemonCrashMonitor::DEATH_MEMORY));
                if !watch.deaths.iter().any(|death| death.pid == exit.pid && death.ended_at == exit.at) {
                    watch.deaths.push(Death {
                        pid: exit.pid,
                        application_id: exit.application_id.clone(),
                        ended_at: exit.at,
                        may_be_any_user_app: matches!(evidence, CrashEvidence::ProcessEnded(_)),
                    });
                }
            }
            CrashEvidence::ProcessStarted(start) => {
                if let Some(application_id) = &start.application_id {
                    // The app runs again: a crash nobody heard about is no longer what an action
                    // meets.
                    watch.notices.retain(|notice| notice.application_id.as_ref() != Some(application_id));
                    let latest = watch.last_starts.entry(application_id.clone()).or_insert(start.at);
                    *latest = (*latest).max(start.at);
                }
            }
            CrashEvidence::LogSignal(_) | CrashEvidence::SystemReport(..) => {}
        }
        let run = Run::of(&evidence);
        let changes = watch.assembler.ingest(evidence, (self.now)());
        // What observers and waiters get: the report as written, with its kept copy.
        let mut published = Vec::new();
        for change in changes {
            let created = matches!(change, CrashAssemblerChange::Created(_));
            let mut report = change.report().clone();
            // A log line or an exit cannot tell a preinstalled app from the user's (and Android's
            // dropbox files GMS as `data_app_crash`): the installed list can.
            if report.process_role == CrashProcessRole::Application
                && report.application_id.as_ref().is_some_and(|id| watch.system_applications.contains(id))
            {
                report.process_role = CrashProcessRole::System;
                watch.assembler.amend(report.clone());
            }
            if created && report.application.is_none() {
                let installed = report.application_id.as_ref().and_then(|id| watch.installed_versions.get(id));
                if let Some(installed) = installed {
                    report.application = Some(installed.clone());
                    watch.assembler.amend(report.clone());
                }
            }
            if let Some(system_report) = &system_report {
                let index = report.sources.iter().rposition(|source| {
                    source.system_report_id.as_deref() == Some(system_report.system_report_id.as_str())
                        && source.file.is_none()
                });
                if let (Some(attachment), Some(index)) = (&system_report.attachment, index) {
                    match self.store.keep(attachment, &report.id) {
                        Ok(file) => {
                            report.sources[index] = report.sources[index].kept_as(file);
                            watch.assembler.amend(report.clone());
                        }
                        Err(error) => LOG.debug(
                            "Crash report source not kept",
                            &[
                                ("crash", LogValue::id(&report.id)),
                                ("error.type", LogValue::public(error.code.as_str())),
                            ],
                        ),
                    }
                }
            }
            self.persist(&report);
            if created
                && report.discovery == CrashDiscovery::Live
                && report.process_role == CrashProcessRole::Application
                && !relaunched(&report, &watch.last_starts)
            {
                watch.notices.push(Notice {
                    crash_id: report.id.clone(),
                    application_id: report.application_id.clone(),
                    noticed_at: (self.now)(),
                });
            }
            published.push(if created {
                CrashAssemblerChange::Created(report)
            } else {
                CrashAssemblerChange::Updated(report)
            });
        }
        for change in &published {
            publish(&mut state, change, device_id);
        }
        drop(state);
        self.follow_up(published, run, device_id);
    }

    /// The reads a piece of evidence asks for, off the response path.
    fn follow_up(self: &Arc<Self>, published: Vec<CrashAssemblerChange>, run: Option<Run>, device_id: &DeviceId) {
        for change in published {
            if let CrashAssemblerChange::Created(report) = change {
                self.complete_version(report, device_id);
            }
        }
        match run {
            Some(Run::Started(application_id)) => {
                let reads = self.state().watches.get(device_id).is_some_and(|watch| {
                    !watch.system_applications.contains(&application_id)
                        && !watch.version_read_for_run.contains(&application_id)
                });
                // Marked only when a read starts: a start inside the rate limit tries again next
                // time.
                if reads
                    && self.refresh_versions(device_id)
                    && let Some(watch) = self.state().watches.get_mut(device_id)
                {
                    watch.version_read_for_run.insert(application_id);
                }
            }
            Some(Run::Ended(application_id)) => {
                if let Some(watch) = self.state().watches.get_mut(device_id) {
                    watch.version_read_for_run.remove(&application_id);
                }
            }
            None => {}
        }
    }

    /// Starts a read of the installed versions; `false` when the rate limit (or a gone watch)
    /// skipped it.
    fn refresh_versions(self: &Arc<Self>, device_id: &DeviceId) -> bool {
        let now = (self.now)();
        {
            let mut state = self.state();
            let Some(watch) = state.watches.get_mut(device_id) else { return false };
            let interval = DaemonCrashMonitor::VERSION_REFRESH_INTERVAL;
            let recent =
                watch.versions_asked_at.is_some_and(|asked| asked.checked_add(interval).is_some_and(|next| now < next));
            if recent {
                return false;
            }
            watch.versions_asked_at = Some(now);
        }
        let inner = self.clone();
        let device_id = device_id.clone();
        tokio::spawn(async move {
            let installed = inner.lookup_applications(device_id.clone()).await;
            inner.remember(&installed, &device_id);
        });
        true
    }

    /// A live crash born without a version (an app not seen yet: installed and crashing before
    /// the refresh) takes the installed app's, read off the response path; the system report's
    /// version, when it comes, replaces it.
    fn complete_version(self: &Arc<Self>, report: CrashReport, device_id: &DeviceId) {
        if report.application.is_some() || report.discovery != CrashDiscovery::Live {
            return;
        }
        let Some(application_id) = report.application_id else { return };
        let inner = self.clone();
        let device_id = device_id.clone();
        tokio::spawn(async move {
            let installed = inner.lookup_applications(device_id.clone()).await;
            let installed = installed
                .into_iter()
                .find(|application| application.application_id == application_id)
                .filter(|application| application.version.is_some() || application.build.is_some());
            let Some(installed) = installed else { return };
            let info = CrashApplicationInfo::new(installed.version, installed.build);
            inner.apply_application(info, &report.id, &device_id);
        });
    }

    fn apply_application(&self, application: CrashApplicationInfo, crash_id: &str, device_id: &DeviceId) {
        let mut state = self.state();
        let Some(watch) = state.watches.get_mut(device_id) else { return };
        let Some(mut report) = watch.assembler.tracked_report(crash_id).cloned() else { return };
        if report.application.is_some() {
            return;
        }
        report.application = Some(application);
        watch.assembler.amend(report.clone());
        self.persist(&report);
        publish(&mut state, &CrashAssemblerChange::Updated(report), device_id);
    }

    fn report_or_none(&self, crash_id: &str) -> Option<CrashReport> {
        match self.store.report(crash_id) {
            Ok(report) => report,
            Err(error) => {
                LOG.debug("Crash unreadable", &[("crash", LogValue::id(crash_id)), ("error", LogValue::error(&error))]);
                None
            }
        }
    }

    /// Whether a process of the action's app ended on the device since `start`. Only a known app
    /// counts: Android reports every process's death, and an action about no app in particular
    /// must not wait on each background process that ends.
    fn died(&self, device_id: &DeviceId, scope: Option<&str>, start: SystemTime) -> bool {
        let Some(scope) = scope else { return false };
        self.state().watches.get(device_id).is_some_and(|watch| {
            watch.deaths.iter().any(|death| {
                death.ended_at >= start
                    && death.application_id.as_deref().map_or(death.may_be_any_user_app, |id| id == scope)
            })
        })
    }

    /// Whether the app was already gone when the action began: its last known event is a death
    /// with no start after it. Not seeing the app then is no news, so no crash grace is owed
    /// (a `wait` on an app that is down answers at once).
    fn was_down(&self, device_id: &DeviceId, scope: Option<&str>, start: SystemTime) -> bool {
        let Some(scope) = scope else { return false };
        let state = self.state();
        let Some(watch) = state.watches.get(device_id) else { return false };
        let death = watch
            .deaths
            .iter()
            .filter(|death| death.application_id.as_deref() == Some(scope) && death.ended_at <= start)
            .map(|death| death.ended_at)
            .max();
        let Some(death) = death else { return false };
        watch.last_starts.get(scope).is_none_or(|started| *started < death)
    }

    fn take_notice(&self, device_id: &DeviceId, scope: Option<&str>) -> Option<Notice> {
        let now = (self.now)();
        let mut state = self.state();
        let watch = state.watches.get_mut(device_id)?;
        watch.notices.retain(|notice| !older_than(now, notice.noticed_at, DaemonCrashMonitor::NOTICE_LIFETIME));
        let index = watch.notices.iter().position(|notice| concerns(notice.application_id.as_deref(), scope))?;
        Some(watch.notices.remove(index))
    }

    fn delivered(&self, crash_id: &str, device_id: &DeviceId) {
        if let Some(watch) = self.state().watches.get_mut(device_id) {
            watch.notices.retain(|notice| notice.crash_id != crash_id);
        }
    }

    /// Stops tracking deleted crashes and gives back their ids.
    fn forget(&self, deleted: Vec<CrashReport>) -> Vec<String> {
        let mut by_device: HashMap<&DeviceId, HashSet<String>> = HashMap::new();
        for report in &deleted {
            by_device.entry(&report.device_id).or_default().insert(report.id.clone());
        }
        let mut state = self.state();
        for (device_id, ids) in by_device {
            if let Some(watch) = state.watches.get_mut(device_id) {
                watch.assembler.forget(&ids);
                watch.notices.retain(|notice| !ids.contains(&notice.crash_id));
            }
        }
        drop(state);
        deleted.into_iter().map(|report| report.id).collect()
    }
}

/// What a piece of evidence says about a user app running.
enum Run {
    Started(String),
    Ended(String),
}

impl Run {
    fn of(evidence: &CrashEvidence) -> Option<Self> {
        match evidence {
            CrashEvidence::ProcessStarted(start) => start.application_id.clone().map(Self::Started),
            CrashEvidence::ProcessExited(exit) | CrashEvidence::ProcessEnded(exit) => {
                exit.application_id.clone().map(Self::Ended)
            }
            CrashEvidence::LogSignal(_) | CrashEvidence::SystemReport(..) => None,
        }
    }
}

fn publish(state: &mut State, change: &CrashAssemblerChange, device_id: &DeviceId) {
    let report = change.report();
    state.observers.retain(|observer| !observer.is_terminated());
    for observer in &state.observers {
        // A consumer that left meanwhile is dropped at the next publish.
        let _ = observer.send(change.clone());
    }
    if matches!(change, CrashAssemblerChange::Created(_))
        && report.discovery == CrashDiscovery::Live
        && report.process_role == CrashProcessRole::Application
    {
        // A crash learned while the action runs is the action's, even when it happened just
        // before the action began (an ANR's report lands seconds after the touch that raised
        // it): only a crash older than its app's latest start is past news.
        let past = state.watches.get(device_id).is_some_and(|watch| relaunched(report, &watch.last_starts));
        let concerned: Vec<u64> = state
            .crash_waiters
            .iter()
            .filter(|(_, waiter)| {
                waiter.device_id == *device_id
                    && (report.occurred_at >= waiter.after || !past)
                    && concerns(report.application_id.as_deref(), waiter.application_id.as_deref())
            })
            .map(|(id, _)| *id)
            .collect();
        for id in concerned {
            if let Some(waiter) = state.crash_waiters.remove(&id) {
                // A wait that was abandoned meanwhile has no use for the answer.
                let _ = waiter.answer.send(report.clone());
            }
        }
    }
    if report.completeness == CrashCompleteness::Complete
        || report.pending_reason == Some(CrashPendingReason::SystemReportNotFound)
    {
        let settled: Vec<u64> =
            state.settle_waiters.iter().filter(|(_, waiter)| waiter.crash_id == report.id).map(|(id, _)| *id).collect();
        for id in settled {
            if let Some(waiter) = state.settle_waiters.remove(&id) {
                // A read that was abandoned meanwhile has no use for the answer.
                let _ = waiter.answer.send(());
            }
        }
    }
}

async fn stopped(stop: CancellationToken, task: JoinHandle<()>) {
    stop.cancel();
    if let Err(error) = task.await {
        LOG.debug("Crash watch task failed", &[("error", LogValue::private(error))]);
    }
}
