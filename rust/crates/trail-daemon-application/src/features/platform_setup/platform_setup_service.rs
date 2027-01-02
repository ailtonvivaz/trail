//! Platform setup for the daemon: one place that detects what each platform lacks, runs the plan
//! as a daemon-owned job, watches it, and tells observers when anything changed.
//!
//! - Providers (one per platform) detect and run steps; nothing here knows what a platform is.
//! - A job belongs to the daemon, not to the caller: it survives the request that started it and
//!   ends only by finishing, failing, a cancel, or [`PlatformSetupService::cancel_all_for_shutdown`].
//! - The platform's own setup and each optional component have a job of their own: one runs, fails or
//!   is cancelled without touching the other.
//! - One watchdog serves every platform (stall, network, timeouts); `bytesPerSecond` appears only
//!   after a steady window.
//! - A terminal outcome stays in the snapshot until the next `start` or until detection says
//!   `ready`. The last job of each platform and component is persisted; one found running after a
//!   restart becomes `interrupted`.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use trail_base::THIS_HOST;

use time::OffsetDateTime;
use tokio::runtime::Handle;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use trail_base::{ChangeSignal, DevicePlatform, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    HostDiskSpace, PlatformSetupBlock, PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupJobState,
    PlatformSetupLicense, PlatformSetupOutcome, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink,
    PlatformSetupProvider, PlatformSetupReason, PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupSnapshot,
    PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ConfirmationScope;

use super::{
    PlatformSetupClock, PlatformSetupDiskSpace, PlatformSetupJobStore, PlatformSetupNetworkMonitoring,
    PlatformSetupTimings, SystemPlatformSetupClock,
};

static LOG: Logger = Logger::new(Area::Daemon, "platform-setup");

/// What a [`PlatformSetupService`] is made of; `new` fills the production pieces.
pub struct PlatformSetupServiceConfiguration {
    pub providers: Vec<Arc<dyn PlatformSetupProvider>>,
    pub store: PlatformSetupJobStore,
    pub clock: Arc<dyn PlatformSetupClock>,
    pub network: Option<Arc<dyn PlatformSetupNetworkMonitoring>>,
    pub disk_space: PlatformSetupDiskSpace,
    pub timings: PlatformSetupTimings,
    pub make_id: Arc<dyn Fn() -> String + Send + Sync>,
}

impl PlatformSetupServiceConfiguration {
    pub fn new(data_directory: &Path) -> Self {
        Self {
            providers: Vec::new(),
            store: PlatformSetupJobStore::new(data_directory),
            clock: Arc::new(SystemPlatformSetupClock),
            network: None,
            disk_space: Arc::new(|| None),
            timings: PlatformSetupTimings::default(),
            make_id: Arc::new(|| uuid::Uuid::new_v4().to_string()),
        }
    }
}

/// What one job sets up: the platform itself, or one optional component of it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PlatformSetupTarget {
    pub platform: DevicePlatform,
    pub component: Option<String>,
}

impl From<DevicePlatform> for PlatformSetupTarget {
    fn from(platform: DevicePlatform) -> Self {
        Self { platform, component: None }
    }
}

impl PlatformSetupTarget {
    fn of(job: &PlatformSetupJobState) -> Self {
        Self { platform: job.platform, component: job.component.clone() }
    }
}

impl std::fmt::Display for PlatformSetupTarget {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.platform.as_str())?;
        self.component.as_ref().map_or(Ok(()), |component| write!(formatter, " {component}"))
    }
}

/// What `start` asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlatformSetupStart {
    pub platform: DevicePlatform,
    pub confirm: bool,
    pub build: Option<String>,
    pub model: Option<String>,
    pub accepted_licenses: Vec<String>,
    pub system_version: Option<String>,
    pub device_name: Option<String>,
    pub components: Vec<String>,
}

impl PlatformSetupStart {
    /// The platform's default plan, confirmed or not.
    pub fn new(platform: DevicePlatform, confirm: bool) -> Self {
        Self {
            platform,
            confirm,
            build: None,
            model: None,
            accepted_licenses: Vec::new(),
            system_version: None,
            device_name: None,
            components: Vec::new(),
        }
    }

    /// The identity of the request: what a second start must repeat to join the live job.
    fn identity(&self) -> PlatformSetupRunInput {
        PlatformSetupRunInput {
            build: self.build.clone(),
            device_type_id: self.model.clone(),
            device_name: self.device_name.clone(),
            system_version: self.system_version.clone(),
            components: self.components.clone(),
            ..PlatformSetupRunInput::default()
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CancelReason {
    User,
    Timeout,
    Network,
    Shutdown,
}

struct Live {
    job_id: String,
    request: PlatformSetupRunInput,
    cancel: CancellationToken,
    done: watch::Receiver<bool>,
    cancel_reason: Option<CancelReason>,
    last_bytes: Option<i64>,
    last_byte_at: OffsetDateTime,
    network_down_since: Option<OffsetDateTime>,
    stalled_since: Option<OffsetDateTime>,
    rate_start: Option<(OffsetDateTime, i64)>,
    /// Where the trailing wake-up of a progress change runs.
    runtime: Handle,
    watchers: Vec<OwnedTask<()>>,
}

/// One step of the plan a job runs: the kind the job exposes plus the component handed to the
/// provider.
struct PlannedStep {
    kind: PlatformSetupStepKind,
    component: Option<String>,
}

#[derive(Default)]
struct State {
    loaded: bool,
    shutting_down: bool,
    entries: HashMap<DevicePlatform, PlatformSetupEntry>,
    jobs: HashMap<PlatformSetupTarget, PlatformSetupJobState>,
    live: HashMap<PlatformSetupTarget, Live>,
    network_down: bool,
    last_notify_at: Option<OffsetDateTime>,
    trailing_notify_scheduled: bool,
    observers: Vec<OwnedTask<()>>,
}

struct Inner {
    optional: HashMap<DevicePlatform, Arc<dyn PlatformSetupProvider>>,
    providers: HashMap<DevicePlatform, Arc<dyn PlatformSetupProvider>>,
    store: PlatformSetupJobStore,
    clock: Arc<dyn PlatformSetupClock>,
    network: Option<Arc<dyn PlatformSetupNetworkMonitoring>>,
    disk_space: PlatformSetupDiskSpace,
    timings: PlatformSetupTimings,
    make_id: Arc<dyn Fn() -> String + Send + Sync>,
    signal: ChangeSignal<()>,
    /// Detection, phase and outcome changes only (never progress), for the host readiness
    /// re-probe.
    structural: ChangeSignal<()>,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct PlatformSetupService {
    inner: Arc<Inner>,
}

fn seconds_between(since: OffsetDateTime, now: OffsetDateTime) -> f64 {
    (now - since).as_seconds_f64()
}

fn no_setup(platform: DevicePlatform) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "There is no setup for this platform.")
        .detail("platform", platform.as_str())
}

impl PlatformSetupService {
    pub fn new(configuration: PlatformSetupServiceConfiguration) -> Self {
        let (optional, providers) = configuration
            .providers
            .into_iter()
            .map(|provider| (provider.platform(), provider))
            .partition(|(_, provider)| provider.optional_component().is_some());
        Self {
            inner: Arc::new(Inner {
                providers,
                optional,
                store: configuration.store,
                clock: configuration.clock,
                network: configuration.network,
                disk_space: configuration.disk_space,
                timings: configuration.timings,
                make_id: configuration.make_id,
                signal: ChangeSignal::new(),
                structural: ChangeSignal::new(),
                state: Mutex::default(),
            }),
        }
    }

    /// Wakes the `platformSetup` topic: phase and outcome changes at once, progress at most every
    /// [`PlatformSetupTimings::progress_interval`]. The observer reads `snapshot` again.
    pub fn changes(&self) -> EventStream<()> {
        self.inner.signal.changes(None)
    }

    /// Wakes on detection, phase and outcome changes, never on progress updates: what the host
    /// readiness re-probe listens to (a multi-GB download must not re-probe four times a second).
    pub fn structural_changes(&self) -> EventStream<()> {
        self.inner.structural.changes(None)
    }

    pub(crate) fn structural_signal(&self) -> ChangeSignal<()> {
        self.inner.structural.clone()
    }

    pub(super) fn has_live_jobs(&self) -> bool {
        !self.inner.lock().live.is_empty()
    }

    /// What every platform needs and every job's state. Detects once, on first use; later
    /// detections come from `detect` and the providers' change signals.
    pub async fn snapshot(&self) -> PlatformSetupSnapshot {
        let missing = {
            let mut state = self.inner.lock();
            self.inner.ensure_loaded(&mut state);
            state.entries.len() < self.inner.providers.len()
        };
        if missing {
            self.inner.detect_all().await;
        }
        self.inner.current_snapshot(&self.inner.lock())
    }

    /// Detects again now (detection is never remembered).
    pub async fn detect(&self) -> PlatformSetupSnapshot {
        self.inner.ensure_loaded(&mut self.inner.lock());
        self.inner.detect_all().await;
        self.inner.current_snapshot(&self.inner.lock())
    }

    /// Re-detects when a provider signals a change (a simulator created outside Trail). Needs a
    /// Tokio runtime.
    pub fn start_observing_providers(&self) {
        let mut state = self.inner.lock();
        if !state.observers.is_empty() {
            return;
        }
        for (platform, provider) in self.inner.providers.iter().chain(&self.inner.optional) {
            let (inner, platform, mut changes) = (Arc::downgrade(&self.inner), *platform, provider.changes());
            state.observers.push(OwnedTask::spawn(async move {
                while changes.next().await.is_some() {
                    let Some(inner) = inner.upgrade() else { return };
                    inner.provider_changed(platform).await;
                }
            }));
        }
    }

    /// Starts the platform's plan, or answers the job already running (idempotent). An optional
    /// component runs beside the platform's own job.
    ///
    /// Refuses, running nothing, when the plan is blocked (`capability_unavailable`, detail
    /// `reason`), the disk is short (`capability_unavailable`, detail `reason` =
    /// `insufficient_disk_space` with `needBytes`/`freeBytes`), or `confirm` is false
    /// (`confirmation_required` with the plan in the details). A device in use blocks like the
    /// toolchain (`device_in_use`, detail `deviceId`). Checks run in this order: live job,
    /// toolchain/disk/device block, licenses (`license_required`, detail `licenses` =
    /// comma-separated ids not accepted yet and not in `accepted_licenses`), confirmation.
    ///
    /// A `model`, `system_version` or `device_name` asks for one more device (an add-device
    /// intent): the provider plans that combination even when the platform is ready, and the
    /// platform's own entry stays as detected.
    pub async fn start(&self, start: PlatformSetupStart) -> TrailResult<PlatformSetupJobState> {
        self.start_job(start, false).await
    }

    pub async fn remove_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailResult<PlatformSetupJobState> {
        let mut start = PlatformSetupStart::new(platform, confirm);
        start.components.push(component);
        self.start_job(start, true).await
    }

    async fn start_job(&self, start: PlatformSetupStart, remove: bool) -> TrailResult<PlatformSetupJobState> {
        let platform = start.platform;
        let mut requested = start.identity();
        requested.remove = remove;
        {
            let mut state = self.inner.lock();
            self.inner.ensure_loaded(&mut state);
            refuse_shutting_down(&state)?;
        }
        let provider = self.inner.providers.get(&platform).cloned().ok_or_else(|| no_setup(platform))?;
        let optional = self
            .inner
            .optional
            .get(&platform)
            .filter(|p| start.components.iter().any(|id| Some(id.as_str()) == p.optional_component()));
        if (remove && optional.is_none()) || (optional.is_some() && start.components.len() != 1) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Choose one optional component for this platform.",
            ));
        }
        let provider = optional.cloned().unwrap_or(provider);
        validate_components(&start, provider.as_ref())?;
        let target = PlatformSetupTarget { platform, component: provider.optional_component().map(str::to_owned) };
        if let Some(job) = join(&self.inner.lock(), &requested, &target)? {
            return Ok(job);
        }

        let is_default = requested == PlatformSetupRunInput::default();
        let entry = if is_default {
            self.inner.detect_platform(provider.as_ref()).await
        } else {
            provider.detect_requested(&requested).await?
        };
        {
            let mut state = self.inner.lock();
            // Only the default plan is what the platform shows; a requested build is this job's alone.
            if is_default {
                apply_detection(&mut state, entry.clone());
            }
            // Another start may have won while detection ran.
            if let Some(job) = join(&state, &requested, &target)? {
                return Ok(job);
            }
        }

        refuse_unsupported_model(start.model.as_deref(), &entry, platform)?;
        if entry.plan.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "There is nothing to set up for this platform.",
            )
            .detail("platform", platform.as_str())
            .detail("status", entry.status.as_str())
            .detail("reason", entry.reason.map_or("none", |reason| reason.as_str())));
        }
        self.refuse_if_blocked(&entry.plan, platform, provider.as_ref()).await?;
        refuse_if_licenses_pending(&entry.licenses, &start.accepted_licenses, platform)?;
        if !start.confirm {
            let device = entry.device.as_ref().map(|device| device.name.as_str());
            return Err(confirmation_refusal(&entry.plan, platform, device));
        }

        let steps: Vec<PlannedStep> =
            entry.plan.iter().map(|step| PlannedStep { kind: step.kind, component: step.component.clone() }).collect();
        let input = PlatformSetupRunInput { accepted_licenses: start.accepted_licenses.clone(), ..requested.clone() };

        let mut state = self.inner.lock();
        refuse_shutting_down(&state)?;
        if let Some(job) = join(&state, &requested, &target)? {
            return Ok(job);
        }
        let now = self.inner.clock.now();
        let mut job = PlatformSetupJobState::new(
            (self.inner.make_id)(),
            platform,
            steps.iter().map(|step| step.kind).collect(),
            PlatformSetupPhase::Preparing,
            now,
            now,
        );
        job.component.clone_from(&target.component);
        job.consecutive_failures = state.jobs.get(&target).map_or(0, |last| last.consecutive_failures);
        state.jobs.insert(target.clone(), job.clone());

        let cancel = CancellationToken::new();
        let (done_sender, done) = watch::channel(false);
        let mut watchers = vec![OwnedTask::spawn(watchdog_loop(
            Arc::downgrade(&self.inner),
            self.inner.clock.clone(),
            self.inner.timings.watchdog_tick,
            target.clone(),
            job.id.clone(),
        ))];
        if let Some(network) = &self.inner.network {
            let (inner, mut reachability) = (Arc::downgrade(&self.inner), network.reachability());
            watchers.push(OwnedTask::spawn(async move {
                while let Some(reachable) = reachability.next().await {
                    let Some(inner) = inner.upgrade() else { return };
                    inner.network_changed(reachable);
                }
            }));
        }
        state.live.insert(
            target.clone(),
            Live {
                job_id: job.id.clone(),
                request: requested,
                cancel: cancel.clone(),
                done,
                cancel_reason: None,
                last_bytes: None,
                last_byte_at: now,
                network_down_since: None,
                stalled_since: None,
                rate_start: None,
                runtime: Handle::current(),
                watchers,
            },
        );
        LOG.info(
            "Platform setup started",
            &[("platform", LogValue::public(platform.as_str())), ("stepCount", LogValue::public(steps.len()))],
        );
        self.inner.notify_now(&mut state, true);
        self.inner.persist(&state);
        // The job belongs to the daemon: it runs on its own task, ended by its own token.
        let (inner, job_id) = (self.inner.clone(), job.id.clone());
        drop(tokio::spawn(async move {
            inner.execute(target, job_id, provider, steps, input, cancel).await;
            done_sender.send_replace(true);
        }));
        Ok(job)
    }

    async fn refuse_if_blocked(
        &self,
        plan: &[PlatformSetupStep],
        platform: DevicePlatform,
        provider: &dyn PlatformSetupProvider,
    ) -> TrailResult<()> {
        for step in plan {
            match &step.blocked_by {
                Some(PlatformSetupBlock::Toolchain { reason }) => {
                    let message = if *reason == PlatformSetupReason::AdministratorUnreachable {
                        "This setup needs an administrator, but Trail is running without a desktop, so Windows cannot ask for one. Run `trail daemon stop`, then start the setup from a terminal opened on the computer itself."
                    } else {
                        "The platform's tools are not ready for setup."
                    };
                    return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
                        .detail("platform", platform.as_str())
                        .detail("reason", reason.as_str()));
                }
                Some(PlatformSetupBlock::DeviceInUse { device_id }) => {
                    return Err(TrailError::new(
                        TrailErrorCode::DeviceInUse,
                        "The device this setup would change is in use.",
                    )
                    .detail("platform", platform.as_str())
                    .detail("deviceId", device_id));
                }
                _ => {}
            }
        }
        // The provider's own volume (the Android SDK may be elsewhere); the startup volume only
        // without one.
        let free = match provider.free_disk_bytes().await {
            Some(free) => Some(free),
            None => (self.inner.disk_space)().map(|disk| disk.free_bytes),
        };
        for step in plan {
            let short = match (&step.blocked_by, step.peak_disk_bytes, free) {
                // The plan's own numbers: detection ran a moment ago and the refusal must match
                // the block.
                (Some(PlatformSetupBlock::InsufficientDisk { need_bytes, free_bytes }), _, _) => {
                    Some((*need_bytes, *free_bytes))
                }
                (_, Some(need), Some(free)) if free < need => Some((need, free)),
                _ => None,
            };
            if let Some((need, free)) = short {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "There is not enough free disk space for this setup.",
                )
                .detail("platform", platform.as_str())
                .detail("reason", "insufficient_disk_space")
                .detail("needBytes", need.to_string())
                .detail("freeBytes", free.to_string()));
            }
        }
        Ok(())
    }

    /// The text of a license the platform lists; the provider answers `target_not_found` for an
    /// id it does not know.
    pub async fn license_text(&self, platform: DevicePlatform, id: &str) -> TrailResult<String> {
        let provider = self.inner.providers.get(&platform).cloned().ok_or_else(|| no_setup(platform))?;
        if let Some(optional) = self.inner.optional.get(&platform).filter(|p| p.provides_license(id)) {
            return optional.license_text(id).await;
        }
        provider.license_text(id).await
    }

    /// Cancels the target's live job and answers once it ended (`cancelled`, unless it failed
    /// first). `None` when it has no running job.
    pub async fn cancel(&self, target: impl Into<PlatformSetupTarget>) -> Option<PlatformSetupJobState> {
        let target = target.into();
        let done = self.inner.request_cancel(&mut self.inner.lock(), &target, CancelReason::User)?;
        ended(done).await;
        self.inner.lock().jobs.get(&target).cloned()
    }

    /// Waits for the target's live job, if any, and answers its state.
    pub async fn wait(&self, target: impl Into<PlatformSetupTarget>) -> Option<PlatformSetupJobState> {
        let target = target.into();
        let done = self.inner.lock().live.get(&target).map(|live| live.done.clone());
        if let Some(done) = done {
            ended(done).await;
        }
        self.inner.lock().jobs.get(&target).cloned()
    }

    /// Quit Trail Completely: cancels every live job and records `interrupted`.
    pub async fn cancel_all_for_shutdown(&self) {
        let jobs: Vec<watch::Receiver<bool>> = {
            let mut state = self.inner.lock();
            self.inner.ensure_loaded(&mut state);
            state.shutting_down = true;
            let targets: Vec<PlatformSetupTarget> = state.live.keys().cloned().collect();
            targets
                .iter()
                .filter_map(|target| self.inner.request_cancel(&mut state, target, CancelReason::Shutdown))
                .collect()
        };
        for done in jobs {
            ended(done).await;
        }
        let observers = std::mem::take(&mut self.inner.lock().observers);
        drop(observers);
    }

    /// One look at a downloading job against the clock and the network. The watchdog calls it
    /// every tick; tests call it after moving their clock.
    pub fn evaluate_watchdog(&self, target: impl Into<PlatformSetupTarget>) {
        self.inner.evaluate_watchdog(&target.into());
    }

    /// The network monitor's answer, applied to every live job at once.
    pub fn network_changed(&self, reachable: bool) {
        self.inner.network_changed(reachable);
    }

    /// English for the CLI and the agent: "Setting up iOS downloads 8.3 GB and needs 12 GB free
    /// while installing." (decimal units, as Finder and Xcode show sizes).
    pub fn confirmation_summary(plan: &[PlatformSetupStep], platform: DevicePlatform, device: Option<&str>) -> String {
        let name = match platform {
            DevicePlatform::Ios => "iOS",
            DevicePlatform::Android => "Android",
        };
        let download: i64 = plan.iter().filter_map(|step| step.download_bytes).sum();
        if let [step] = plan
            && step.kind == PlatformSetupStepKind::Remove
        {
            return format!(
                "Remove {} for {name} from {THIS_HOST}.",
                step.component.as_deref().unwrap_or("the component")
            );
        }
        if plan.iter().any(|step| step.component.as_deref() == Some("apple-usb-service")) {
            let effect = if download > 0 {
                format!("downloads {} from Apple and installs Apple Mobile Device Support", size_text(download))
            } else {
                "starts Apple Mobile Device Service".to_owned()
            };
            return format!("Setting up {name} {effect}. Windows may ask for an administrator.");
        }
        if download <= 0 {
            let creates_only = matches!(plan, [step] if step.kind == PlatformSetupStepKind::CreateDevice);
            if let Some(device) = device.filter(|_| creates_only) {
                let kind = if platform == DevicePlatform::Ios { "simulator" } else { "virtual device" };
                return format!("Setting up {name} creates a {kind}: {device}.");
            }
            return format!("Setting up {name} changes system files on {THIS_HOST}.");
        }
        let mut text = format!("Setting up {name} downloads {}", size_text(download));
        if let Some(peak) = plan.iter().filter_map(|step| step.peak_disk_bytes).max() {
            text.push_str(&format!(" and needs {} free while installing", size_text(peak)));
        }
        text.push('.');
        text
    }
}

/// The job's own task raises the flag as it ends; a task that is gone ended too.
async fn ended(mut done: watch::Receiver<bool>) {
    let _ = done.wait_for(|done| *done).await;
}

async fn watchdog_loop(
    inner: Weak<Inner>,
    clock: Arc<dyn PlatformSetupClock>,
    tick: f64,
    target: PlatformSetupTarget,
    job_id: String,
) {
    loop {
        clock.sleep(tick).await;
        let Some(inner) = inner.upgrade() else { return };
        if inner.lock().live.get(&target).is_none_or(|live| live.job_id != job_id) {
            return;
        }
        inner.evaluate_watchdog(&target);
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn ensure_loaded(&self, state: &mut State) {
        if state.loaded {
            return;
        }
        state.loaded = true;
        for job in self.store.load() {
            state.jobs.insert(PlatformSetupTarget::of(&job), job);
        }
    }

    fn persist(&self, state: &State) {
        let jobs: Vec<PlatformSetupJobState> =
            DevicePlatform::ALL.into_iter().flat_map(|platform| jobs_of(state, platform)).collect();
        if let Err(error) = self.store.save(&jobs) {
            LOG.warning("Platform setup jobs could not be saved", &[("reason", LogValue::error(&error))]);
        }
    }

    fn notify_now(&self, state: &mut State, structural: bool) {
        state.last_notify_at = Some(self.clock.now());
        self.signal.notify_all();
        if structural {
            self.structural.notify_all();
        }
    }

    /// Progress-only changes: at most one wake-up per interval, the last change always reaching
    /// observers through a trailing wake-up.
    fn notify_progress(self: &Arc<Self>, state: &mut State, runtime: &Handle) {
        let now = self.clock.now();
        let interval = self.timings.progress_interval;
        let since = state.last_notify_at.map(|last| seconds_between(last, now)).filter(|since| *since < interval);
        let Some(since) = since else {
            self.notify_now(state, false);
            return;
        };
        if state.trailing_notify_scheduled {
            return;
        }
        state.trailing_notify_scheduled = true;
        let (inner, clock) = (Arc::downgrade(self), self.clock.clone());
        drop(runtime.spawn(async move {
            clock.sleep(interval - since).await;
            let Some(inner) = inner.upgrade() else { return };
            let mut state = inner.lock();
            state.trailing_notify_scheduled = false;
            inner.notify_now(&mut state, false);
        }));
    }

    async fn detect_platform(&self, provider: &dyn PlatformSetupProvider) -> PlatformSetupEntry {
        let mut entry = provider.detect().await;
        if let Some(extra) = self.optional.get(&entry.platform) {
            entry.components.extend(extra.detect().await.components);
        }
        entry
    }

    async fn detect_all(&self) {
        let mut platforms: Vec<DevicePlatform> = self.providers.keys().copied().collect();
        platforms.sort_by_key(|platform| platform.as_str());
        for platform in platforms {
            let Some(provider) = self.providers.get(&platform) else { continue };
            let entry = self.detect_platform(provider.as_ref()).await;
            apply_detection(&mut self.lock(), entry);
        }
        let mut state = self.lock();
        self.notify_now(&mut state, true);
        self.persist(&state);
    }

    async fn provider_changed(&self, platform: DevicePlatform) {
        let Some(provider) = self.providers.get(&platform) else { return };
        let entry = self.detect_platform(provider.as_ref()).await;
        let mut state = self.lock();
        apply_detection(&mut state, entry);
        self.notify_now(&mut state, true);
        self.persist(&state);
    }

    fn current_snapshot(&self, state: &State) -> PlatformSetupSnapshot {
        let platforms = DevicePlatform::ALL
            .into_iter()
            .filter(|platform| self.providers.contains_key(platform))
            .map(|platform| {
                let mut entry = state
                    .entries
                    .get(&platform)
                    .cloned()
                    .unwrap_or_else(|| PlatformSetupEntry::new(platform, PlatformSetupStatus::Checking));
                (entry.component_jobs, entry.job) = (Vec::new(), None);
                for job in jobs_of(state, platform) {
                    if job.component.is_some() {
                        entry.component_jobs.push(job);
                    } else {
                        entry.job = Some(job);
                    }
                }
                entry
            })
            .collect();
        let disk = (self.disk_space)().unwrap_or_else(|| HostDiskSpace { free_bytes: 0, volume: "/".to_owned() });
        PlatformSetupSnapshot { platforms, disk }
    }

    async fn execute(
        self: Arc<Self>,
        target: PlatformSetupTarget,
        job_id: String,
        provider: Arc<dyn PlatformSetupProvider>,
        steps: Vec<PlannedStep>,
        input: PlatformSetupRunInput,
        cancel: CancellationToken,
    ) {
        let platform = target.platform;
        // Progress is applied as the provider reports it, so before the outcome.
        let (inner, reported, of) = (Arc::downgrade(&self), job_id.clone(), target.clone());
        let progress: PlatformSetupProgressSink = Arc::new(move |update| {
            if let Some(inner) = inner.upgrade() {
                inner.apply(&update, &of, &reported);
            }
        });
        let run = async {
            for (index, step) in steps.iter().enumerate() {
                self.enter(step.kind, index, &target, &job_id);
                let mut step_input = input.clone();
                step_input.component.clone_from(&step.component);
                provider.run(step.kind, step_input, progress.clone()).await?;
            }
            Ok::<(), PlatformSetupRunFailure>(())
        };
        // Cancelling drops the run, which is how a provider's step is cancelled.
        let failure = tokio::select! {
            biased;
            () = cancel.cancelled() => Some(None),
            result = run => result.err().map(Some),
        };
        let reason = self.lock().live.get(&target).and_then(|live| live.cancel_reason);
        let outcome = match failure {
            None => PlatformSetupOutcome::Succeeded {},
            Some(failure) => outcome_of(failure.as_ref(), reason, platform),
        };
        provider.run_ended().await;
        // Only the person's Cancel throws the partial away; a quit or restart may resume it.
        if outcome == (PlatformSetupOutcome::Cancelled {}) && reason == Some(CancelReason::User) {
            provider.discard_partial_work().await;
        }
        // A component's job stays listed after it ends, next to the component: both say the same.
        let detect_first = target.component.is_some();
        let primary = self.providers.get(&platform).filter(|_| outcome != (PlatformSetupOutcome::Interrupted {}));
        if let Some(primary) = primary.filter(|_| detect_first) {
            let entry = self.detect_platform(primary.as_ref()).await;
            apply_detection(&mut self.lock(), entry);
        }
        self.finish(&target, &job_id, outcome);
        if let Some(primary) = primary.filter(|_| !detect_first) {
            let entry = self.detect_platform(primary.as_ref()).await;
            let mut state = self.lock();
            apply_detection(&mut state, entry);
            self.notify_now(&mut state, true);
            self.persist(&state);
        }
    }

    /// The live job `job_id` of `target`, while it is neither cancelled nor ended.
    fn running<'a>(
        state: &'a mut State,
        target: &PlatformSetupTarget,
        job_id: &str,
    ) -> Option<(&'a mut PlatformSetupJobState, &'a mut Live)> {
        let live = state.live.get_mut(target)?;
        let job = state.jobs.get_mut(target)?;
        (live.job_id == job_id && live.cancel_reason.is_none() && job.outcome.is_none()).then_some((job, live))
    }

    fn enter(&self, step: PlatformSetupStepKind, index: usize, target: &PlatformSetupTarget, job_id: &str) {
        let mut state = self.lock();
        let now = self.clock.now();
        let Some((job, live)) = Self::running(&mut state, target, job_id) else { return };
        job.phase = match step {
            PlatformSetupStepKind::Download => PlatformSetupPhase::Preparing,
            PlatformSetupStepKind::Install => PlatformSetupPhase::Installing,
            PlatformSetupStepKind::Remove => PlatformSetupPhase::Preparing,
            PlatformSetupStepKind::CreateDevice => PlatformSetupPhase::Creating,
        };
        job.step_index = i64::try_from(index).ok();
        job.bytes_resumed_from = None;
        job.bytes_per_second = None;
        job.updated_at = now;
        live.rate_start = None;
        self.notify_now(&mut state, true);
        self.persist(&state);
    }

    fn apply(self: &Arc<Self>, update: &PlatformSetupProgress, target: &PlatformSetupTarget, job_id: &str) {
        let mut state = self.lock();
        let now = self.clock.now();
        let Some((job, live)) = Self::running(&mut state, target, job_id) else { return };
        let before = job.phase;
        if let Some(resumed) = update.resumed_from_bytes {
            // The provider resumed a partial file: the job can be resumed after a cancel or
            // failure.
            job.bytes_resumed_from = Some(resumed);
            job.resumable = true;
        }
        match update.phase {
            PlatformSetupPhase::Downloading => {
                if let Some(done) = update.bytes_done {
                    let increased = live.last_bytes.is_none_or(|last| done > last);
                    if update.bytes_total.is_some() {
                        job.bytes_total = update.bytes_total;
                    }
                    if increased {
                        live.last_bytes = Some(done);
                        live.last_byte_at = now;
                        live.stalled_since = None;
                        live.network_down_since = None;
                        job.bytes_done = Some(done);
                        job.phase = PlatformSetupPhase::Downloading;
                        match live.rate_start {
                            Some((at, bytes)) => {
                                let elapsed = seconds_between(at, now);
                                if elapsed >= self.timings.rate_window && done > bytes {
                                    job.bytes_per_second = Some((done - bytes) as f64 / elapsed);
                                    if elapsed >= self.timings.rate_window * 3.0 {
                                        live.rate_start = Some((now, done));
                                    }
                                }
                            }
                            None => live.rate_start = Some((now, done)),
                        }
                    }
                } else if job.phase == PlatformSetupPhase::Preparing {
                    job.phase = PlatformSetupPhase::Downloading;
                    live.last_byte_at = now;
                }
            }
            other => {
                job.phase = other;
                job.bytes_per_second = None;
                live.rate_start = None;
            }
        }
        job.updated_at = now;
        let changed = job.phase != before;
        let runtime = live.runtime.clone();
        if changed {
            self.notify_now(&mut state, true);
            self.persist(&state);
        } else {
            self.notify_progress(&mut state, &runtime);
        }
    }

    fn finish(&self, target: &PlatformSetupTarget, job_id: &str, outcome: PlatformSetupOutcome) {
        let mut state = self.lock();
        if state.live.get(target).is_none_or(|live| live.job_id != job_id) || !state.jobs.contains_key(target) {
            return;
        }
        let watchers = state.live.remove(target).map(|live| live.watchers);
        drop(watchers);
        let now = self.clock.now();
        let Some(job) = state.jobs.get_mut(target) else { return };
        job.outcome = Some(outcome);
        job.bytes_per_second = None;
        job.updated_at = now;
        match outcome {
            PlatformSetupOutcome::Failed { .. } => job.consecutive_failures += 1,
            PlatformSetupOutcome::Succeeded {} => job.consecutive_failures = 0,
            PlatformSetupOutcome::Cancelled {} | PlatformSetupOutcome::Interrupted {} => {}
        }
        LOG.info(
            "Platform setup ended",
            &[
                ("platform", LogValue::public(target.platform.as_str())),
                ("failures", LogValue::public(job.consecutive_failures)),
            ],
        );
        self.notify_now(&mut state, true);
        self.persist(&state);
    }

    /// Marks the live job as being cancelled for `reason` and cancels its run; the run's own
    /// ending records the outcome. `None` when no job runs.
    fn request_cancel(
        &self,
        state: &mut State,
        target: &PlatformSetupTarget,
        reason: CancelReason,
    ) -> Option<watch::Receiver<bool>> {
        let now = self.clock.now();
        let live = state.live.get_mut(target)?;
        live.cancel_reason.get_or_insert(reason);
        let (cancel, done) = (live.cancel.clone(), live.done.clone());
        if let Some(job) = state.jobs.get_mut(target)
            && job.outcome.is_none()
            && job.phase != PlatformSetupPhase::Cancelling
        {
            job.phase = PlatformSetupPhase::Cancelling;
            job.bytes_per_second = None;
            job.updated_at = now;
            self.notify_now(state, true);
        }
        cancel.cancel();
        Some(done)
    }

    fn evaluate_watchdog(&self, target: &PlatformSetupTarget) {
        let mut state = self.lock();
        let network_down = state.network_down;
        let Some(job_id) = state.live.get(target).map(|live| live.job_id.clone()) else { return };
        let Some((job, live)) = Self::running(&mut state, target, &job_id) else { return };
        if !matches!(
            job.phase,
            PlatformSetupPhase::Downloading | PlatformSetupPhase::Stalled | PlatformSetupPhase::WaitingNetwork
        ) {
            return;
        }
        let now = self.clock.now();
        let before = job.phase;
        let mut abort = None;
        if network_down {
            let since = *live.network_down_since.get_or_insert(now);
            live.stalled_since = None;
            live.rate_start = None;
            job.phase = PlatformSetupPhase::WaitingNetwork;
            job.bytes_per_second = None;
            if seconds_between(since, now) >= self.timings.network_timeout {
                abort = Some(CancelReason::Network);
            }
        } else {
            if live.network_down_since.take().is_some() {
                // Back online: bytes get a fresh stall window.
                live.last_byte_at = now;
            }
            if seconds_between(live.last_byte_at, now) >= self.timings.stall_after {
                let since = *live.stalled_since.get_or_insert(now);
                live.rate_start = None;
                job.phase = PlatformSetupPhase::Stalled;
                job.bytes_per_second = None;
                if seconds_between(since, now) >= self.timings.stall_timeout {
                    abort = Some(CancelReason::Timeout);
                }
            } else if job.phase != PlatformSetupPhase::Downloading {
                live.stalled_since = None;
                job.phase = PlatformSetupPhase::Downloading;
            }
        }
        if job.phase != before {
            job.updated_at = now;
            LOG.debug(
                "Platform setup phase changed by the watchdog",
                &[
                    ("platform", LogValue::public(target.platform.as_str())),
                    ("from", LogValue::public(before.as_str())),
                    ("to", LogValue::public(job.phase.as_str())),
                ],
            );
            self.notify_now(&mut state, true);
            self.persist(&state);
        }
        if let Some(reason) = abort {
            self.request_cancel(&mut state, target, reason);
        }
    }

    fn network_changed(&self, reachable: bool) {
        let targets: Vec<PlatformSetupTarget> = {
            let mut state = self.lock();
            state.network_down = !reachable;
            state.live.keys().cloned().collect()
        };
        for target in &targets {
            self.evaluate_watchdog(target);
        }
    }
}

/// The platform's own job, then its components' in the order of their names.
fn jobs_of(state: &State, platform: DevicePlatform) -> Vec<PlatformSetupJobState> {
    let mut jobs: Vec<_> = state.jobs.values().filter(|job| job.platform == platform).cloned().collect();
    jobs.sort_by(|a, b| a.component.cmp(&b.component));
    jobs
}

/// A finished job stays until the next start or until the platform is `ready`. An optional component's
/// job stays until the next start: the platform being ready says nothing about it.
fn apply_detection(state: &mut State, entry: PlatformSetupEntry) {
    let platform = entry.platform;
    let ready = entry.status == PlatformSetupStatus::Ready;
    state.entries.insert(platform, entry);
    let own = PlatformSetupTarget::from(platform);
    if ready && !state.live.contains_key(&own) && state.jobs.get(&own).is_some_and(|job| job.outcome.is_some()) {
        state.jobs.remove(&own);
    }
}

fn outcome_of(
    failure: Option<&PlatformSetupRunFailure>,
    reason: Option<CancelReason>,
    platform: DevicePlatform,
) -> PlatformSetupOutcome {
    let failed = |class| PlatformSetupOutcome::Failed { class };
    match reason {
        Some(CancelReason::User) => return PlatformSetupOutcome::Cancelled {},
        Some(CancelReason::Timeout) => return failed(PlatformSetupFailureClass::Timeout),
        Some(CancelReason::Network) => return failed(PlatformSetupFailureClass::Network),
        Some(CancelReason::Shutdown) => return PlatformSetupOutcome::Interrupted {},
        None => {}
    }
    match failure {
        None => PlatformSetupOutcome::Cancelled {},
        Some(PlatformSetupRunFailure::Step(error)) => {
            LOG.debug(
                "Platform setup step failed",
                &[
                    ("platform", LogValue::public(platform.as_str())),
                    ("class", LogValue::public(error.failure_class().as_str())),
                    ("detail", LogValue::private(error.detail())),
                ],
            );
            failed(error.failure_class())
        }
        Some(PlatformSetupRunFailure::Trail(error)) => {
            LOG.debug(
                "Platform setup step failed with a Trail error",
                &[("platform", LogValue::public(platform.as_str())), ("reason", LogValue::error(error))],
            );
            match error.code {
                TrailErrorCode::Cancelled => PlatformSetupOutcome::Cancelled {},
                TrailErrorCode::Timeout => failed(PlatformSetupFailureClass::Timeout),
                _ => failed(PlatformSetupFailureClass::Unknown),
            }
        }
    }
}

fn refuse_shutting_down(state: &State) -> TrailResult<()> {
    if state.shutting_down {
        return Err(TrailError::new(
            TrailErrorCode::DaemonUnavailable,
            "Trail is shutting down; platform setup cannot start.",
        ));
    }
    Ok(())
}

/// A start while a job runs joins it only when it asks for the same thing; another request is
/// refused, running nothing, so a different model or build is never silently dropped. `None` when
/// no job runs.
fn join(
    state: &State,
    requested: &PlatformSetupRunInput,
    target: &PlatformSetupTarget,
) -> TrailResult<Option<PlatformSetupJobState>> {
    let Some(live) = state.live.get(target) else { return Ok(None) };
    if live.request != *requested {
        LOG.debug(
            "Platform setup start refused: another request is running",
            &[("platform", LogValue::public(target.platform.as_str()))],
        );
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            format!("A setup is already running for {target}."),
        )
        .detail("platform", target.platform.as_str())
        .detail("reason", "setup_already_running"));
    }
    Ok(state.jobs.get(target).cloned())
}

/// `components` asks for a narrower plan than the platform's: only what the provider lists as
/// supported, and never together with an add-device request.
fn validate_components(start: &PlatformSetupStart, provider: &dyn PlatformSetupProvider) -> TrailResult<()> {
    if start.components.is_empty() {
        return Ok(());
    }
    let platform = start.platform.as_str();
    let supported: HashSet<String> = provider.supported_components().into_iter().collect();
    let unsupported: Vec<&str> =
        start.components.iter().map(String::as_str).filter(|component| !supported.contains(*component)).collect();
    if !unsupported.is_empty() {
        let hint = if supported.is_empty() {
            format!("{platform} has no components to set up alone; start it without components.")
        } else {
            format!(
                "Supported for {platform}: {}; or start without components.",
                provider.supported_components().join(", ")
            )
        };
        let message = format!("Unsupported component: {}. {hint}", unsupported.join(", "));
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, message)
            .detail("platform", platform)
            .detail("components", unsupported.join(",")));
    }
    if start.build.is_some() || start.model.is_some() || start.system_version.is_some() || start.device_name.is_some() {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "components cannot be combined with build, model, systemVersion or name. Start them separately.",
        )
        .detail("platform", platform));
    }
    Ok(())
}

/// A model the planned system does not run: the catalog's `modelIds` for that system say so.
/// Nothing is refused when the catalog does not list the system or lists no models for it.
fn refuse_unsupported_model(
    model: Option<&str>,
    entry: &PlatformSetupEntry,
    platform: DevicePlatform,
) -> TrailResult<()> {
    let Some(model) = model else { return Ok(()) };
    let Some(build) = entry.system.as_ref().and_then(|system| system.build.as_ref()) else { return Ok(()) };
    let system = entry
        .catalog
        .as_ref()
        .and_then(|catalog| catalog.systems.iter().find(|system| system.build.as_ref() == Some(build)));
    let Some(system) = system else { return Ok(()) };
    let Some(supported) = &system.model_ids else { return Ok(()) };
    if supported.iter().any(|id| id == model) {
        return Ok(());
    }
    let message = format!(
        "{} does not run the model {model}. Pick one from the catalog's modelIds for that system.",
        system.version
    );
    Err(TrailError::new(TrailErrorCode::InvalidArgument, message)
        .detail("platform", platform.as_str())
        .detail("model", model)
        .detail("system", &system.version)
        .detail("supportedModels", supported.join(",")))
}

fn refuse_if_licenses_pending(
    licenses: &[PlatformSetupLicense],
    accepted: &[String],
    platform: DevicePlatform,
) -> TrailResult<()> {
    let pending: Vec<&str> = licenses
        .iter()
        .filter(|license| !license.accepted && !accepted.contains(&license.id))
        .map(|license| license.id.as_str())
        .collect();
    if pending.is_empty() {
        return Ok(());
    }
    Err(TrailError::new(TrailErrorCode::LicenseRequired, "This setup needs its licenses accepted first.")
        .detail("platform", platform.as_str())
        .detail("licenses", pending.join(",")))
}

fn size_text(bytes: i64) -> String {
    let gigabytes = bytes as f64 / 1e9;
    if gigabytes >= 10.0 {
        format!("{} GB", gigabytes.round() as i64)
    } else if gigabytes >= 1.0 {
        format!("{gigabytes:.1} GB")
    } else {
        format!("{} MB", (bytes as f64 / 1e6).round() as i64)
    }
}

fn confirmation_refusal(plan: &[PlatformSetupStep], platform: DevicePlatform, device: Option<&str>) -> TrailError {
    let steps: Vec<&str> = plan.iter().map(|step| step.kind.as_str()).collect();
    let mut error =
        TrailError::new(TrailErrorCode::ConfirmationRequired, "Setting up this platform needs your confirmation.")
            .detail("effect", "platform.setup")
            // Asked on every start: there is no Session to hold the answer.
            .detail("scope", ConfirmationScope::EveryCall.as_str())
            .detail("platform", platform.as_str())
            .detail("summary", PlatformSetupService::confirmation_summary(plan, platform, device))
            .detail("steps", steps.join(","));
    let download: i64 = plan.iter().filter_map(|step| step.download_bytes).sum();
    if download > 0 {
        error = error.detail("downloadBytes", download.to_string());
    }
    if let Some(peak) = plan.iter().filter_map(|step| step.peak_disk_bytes).max() {
        error = error.detail("peakDiskBytes", peak.to_string());
    }
    error
}
