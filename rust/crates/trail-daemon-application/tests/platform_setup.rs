//! The platform setup service: idempotence, refusals, the watchdog and the job's life.

use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use tempfile::TempDir;
use time::{Duration, OffsetDateTime};
use tokio::sync::Semaphore;
use trail_base::{
    Buffering, DevicePlatform, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_daemon_application::{
    DaemonApplication, DaemonApplicationConfiguration, PlatformSetupClock, PlatformSetupJobStore,
    PlatformSetupNetworkMonitoring, PlatformSetupService, PlatformSetupServiceConfiguration, PlatformSetupStart,
    PlatformSetupTarget,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{
    HostDiskSpace, PlatformSetupBlock, PlatformSetupCatalog, PlatformSetupEntry, PlatformSetupFailureClass,
    PlatformSetupJobState, PlatformSetupLicense, PlatformSetupModel, PlatformSetupOutcome, PlatformSetupPhase,
    PlatformSetupProgress, PlatformSetupProgressSink, PlatformSetupProvider, PlatformSetupReason,
    PlatformSetupRunError, PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep,
    PlatformSetupStepKind, PlatformSetupSystem, PlatformSystemFact,
};

const IOS: DevicePlatform = DevicePlatform::Ios;
use PlatformSetupStepKind::{CreateDevice, Download, Install};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Lets the other tasks run until the condition holds.
macro_rules! wait_until {
    ($condition:expr) => {{
        for _ in 0..10_000 {
            if $condition {
                break;
            }
            tokio::task::yield_now().await;
        }
        assert!($condition, "the condition never held");
    }};
}

/// Time that moves only when the test says so; sleeping never returns until cancelled.
struct FakeClock(Mutex<OffsetDateTime>);

impl FakeClock {
    fn advance(&self, seconds: i64) {
        *lock(&self.0) += Duration::seconds(seconds);
    }
}

fn start_date() -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap()
}

#[async_trait]
impl PlatformSetupClock for FakeClock {
    fn now(&self) -> OffsetDateTime {
        *lock(&self.0)
    }

    async fn sleep(&self, _seconds: f64) {
        std::future::pending().await
    }
}

#[derive(Default)]
struct FakeNetwork(Mutex<Vec<EventSender<bool>>>);

impl FakeNetwork {
    fn set(&self, reachable: bool) {
        for sender in lock(&self.0).iter() {
            sender.send(reachable);
        }
    }
}

impl PlatformSetupNetworkMonitoring for FakeNetwork {
    fn reachability(&self) -> EventStream<bool> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        lock(&self.0).push(sender);
        stream
    }
}

type Script = Arc<
    dyn Fn(
            PlatformSetupStepKind,
            PlatformSetupRunInput,
            PlatformSetupProgressSink,
        ) -> BoxFuture<'static, Result<(), PlatformSetupRunFailure>>
        + Send
        + Sync,
>;

struct FakeProvider {
    optional: bool,
    entry: Mutex<PlatformSetupEntry>,
    script: Mutex<Option<Script>>,
    runs: Mutex<Vec<PlatformSetupStepKind>>,
    inputs: Mutex<Vec<PlatformSetupRunInput>>,
    discards: Mutex<usize>,
}

impl FakeProvider {
    fn new(entry: PlatformSetupEntry) -> Arc<Self> {
        Arc::new(Self {
            optional: false,
            entry: Mutex::new(entry),
            script: Mutex::default(),
            runs: Mutex::default(),
            inputs: Mutex::default(),
            discards: Mutex::default(),
        })
    }

    fn set_script(&self, script: Script) {
        *lock(&self.script) = Some(script);
    }

    fn runs(&self) -> Vec<PlatformSetupStepKind> {
        lock(&self.runs).clone()
    }

    fn inputs(&self) -> Vec<PlatformSetupRunInput> {
        lock(&self.inputs).clone()
    }
}

#[async_trait]
impl PlatformSetupProvider for FakeProvider {
    fn optional_component(&self) -> Option<&'static str> {
        self.optional.then_some("app-instance")
    }

    fn supported_components(&self) -> Vec<String> {
        self.optional_component().into_iter().map(String::from).collect()
    }

    fn platform(&self) -> DevicePlatform {
        IOS
    }

    async fn detect(&self) -> PlatformSetupEntry {
        if self.optional {
            // Checking an installed package takes time: others run meanwhile.
            tokio::task::yield_now().await;
        }
        lock(&self.entry).clone()
    }

    fn changes(&self) -> EventStream<()> {
        event_stream(Buffering::Newest(1)).1
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        lock(&self.runs).push(step);
        lock(&self.inputs).push(input.clone());
        let script = lock(&self.script).clone();
        match script {
            Some(script) => script(step, input, progress).await,
            None => Ok(()),
        }
    }

    async fn discard_partial_work(&self) {
        *lock(&self.discards) += 1;
    }
}

fn step(kind: PlatformSetupStepKind) -> PlatformSetupStep {
    PlatformSetupStep::new(kind)
}

fn missing_entry(blocked: Option<PlatformSetupBlock>, peak: Option<i64>) -> PlatformSetupEntry {
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.reason = Some(PlatformSetupReason::RuntimeMissing);
    let mut download = step(Download);
    download.download_bytes = Some(1_000);
    download.peak_disk_bytes = peak;
    download.blocked_by = blocked;
    entry.plan = vec![download, step(Install), step(CreateDevice)];
    entry
}

fn ready_entry() -> PlatformSetupEntry {
    PlatformSetupEntry::new(IOS, PlatformSetupStatus::Ready)
}

struct Harness {
    service: PlatformSetupService,
    provider: Arc<FakeProvider>,
    clock: Arc<FakeClock>,
    network: Arc<FakeNetwork>,
    directory: Arc<TempDir>,
}

impl Harness {
    async fn job(&self) -> Option<PlatformSetupJobState> {
        job_of(&self.service).await
    }
}

async fn job_of(service: &PlatformSetupService) -> Option<PlatformSetupJobState> {
    service.snapshot().await.platforms.into_iter().next().and_then(|entry| entry.job)
}

/// The job of the one optional component, which runs beside the platform's own.
async fn component_job(service: &PlatformSetupService) -> Option<PlatformSetupJobState> {
    service.snapshot().await.platforms.into_iter().next().and_then(|mut entry| entry.component_jobs.pop())
}

fn harness_in(directory: Arc<TempDir>, entry: PlatformSetupEntry, free_bytes: i64) -> Harness {
    let provider = FakeProvider::new(entry);
    let clock = Arc::new(FakeClock(Mutex::new(start_date())));
    let network = Arc::new(FakeNetwork::default());
    let ids = Mutex::new(0);
    let mut configuration = PlatformSetupServiceConfiguration::new(directory.path());
    configuration.providers = vec![provider.clone()];
    configuration.clock = clock.clone();
    configuration.network = Some(network.clone());
    configuration.disk_space = Arc::new(move || Some(HostDiskSpace { free_bytes, volume: "/".to_owned() }));
    configuration.make_id = Arc::new(move || {
        let mut ids = lock(&ids);
        *ids += 1;
        format!("job-{ids}")
    });
    Harness { service: PlatformSetupService::new(configuration), provider, clock, network, directory }
}

fn harness_with(entry: PlatformSetupEntry) -> Harness {
    harness_in(Arc::new(tempfile::tempdir().unwrap()), entry, 100_000_000_000)
}

fn harness() -> Harness {
    harness_with(missing_entry(None, None))
}

fn confirmed() -> PlatformSetupStart {
    PlatformSetupStart::new(IOS, true)
}

fn unconfirmed() -> PlatformSetupStart {
    PlatformSetupStart::new(IOS, false)
}

fn refusal<T: std::fmt::Debug>(result: TrailResult<T>) -> TrailError {
    result.unwrap_err()
}

fn progress(phase: PlatformSetupPhase, done: i64, total: i64) -> PlatformSetupProgress {
    let mut progress = PlatformSetupProgress::new(phase);
    progress.bytes_done = Some(done);
    progress.bytes_total = Some(total);
    progress
}

fn downloaded(done: i64, total: i64) -> PlatformSetupProgress {
    progress(PlatformSetupPhase::Downloading, done, total)
}

type Sink = Arc<Mutex<Option<PlatformSetupProgressSink>>>;

/// Reports the given progress on download, keeps the sink, then holds the job open until
/// cancelled.
fn holding(first: PlatformSetupProgress) -> (Script, Sink) {
    let sink = Sink::default();
    let kept = sink.clone();
    let script: Script = Arc::new(move |kind, _, report| {
        let (kept, first) = (kept.clone(), first.clone());
        Box::pin(async move {
            if kind != Download {
                return Ok(());
            }
            report(first);
            *lock(&kept) = Some(report);
            std::future::pending().await
        })
    });
    (script, sink)
}

fn holding_download() -> (Script, Sink) {
    holding(downloaded(100, 1_000))
}

fn send(sink: &Sink, update: PlatformSetupProgress) {
    let report = lock(sink).clone().unwrap();
    report(update);
}

/// Holds every step until the gate opens.
fn gated(gate: &Arc<Semaphore>) -> Script {
    let gate = gate.clone();
    Arc::new(move |_, _, _| {
        let gate = gate.clone();
        Box::pin(async move {
            drop(gate.acquire().await);
            Ok(())
        })
    })
}

async fn downloading(harness: &Harness) -> Sink {
    let (script, sink) = holding_download();
    harness.provider.set_script(script);
    harness.service.start(confirmed()).await.unwrap();
    wait_until!(lock(&sink).is_some());
    sink
}

#[tokio::test]
async fn automatic_replacement_waits_for_a_setup_job_after_its_start_request_returns() {
    let directory = tempfile::tempdir().unwrap();
    let runtime = DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new("boot", Vec::new())).unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
    let gate = Arc::new(Semaphore::new(0));
    let provider = FakeProvider::new(missing_entry(None, None));
    provider.set_script(gated(&gate));
    configuration.platform_setup_providers = vec![provider];
    configuration.platform_setup_disk_space =
        Arc::new(|| Some(HostDiskSpace { free_bytes: 100_000_000_000, volume: "/".to_owned() }));
    let application = DaemonApplication::new(configuration);
    let service = application.platform_setup();
    service.start(confirmed()).await.unwrap();
    let error = application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    gate.add_permits(1);
    let job = service.wait(IOS).await.unwrap();
    assert_eq!(job.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    application.retire_if_idle().unwrap().await;
}

#[tokio::test]
async fn a_second_start_of_a_live_job_is_the_same_job_and_runs_once() {
    let harness = harness();
    let gate = Arc::new(Semaphore::new(0));
    harness.provider.set_script(gated(&gate));

    let first = harness.service.start(confirmed()).await.unwrap();
    let second = harness.service.start(confirmed()).await.unwrap();
    assert_eq!(first.id, second.id);
    // Even a repeat without confirmation answers the live job instead of refusing.
    let third = harness.service.start(unconfirmed()).await.unwrap();
    assert_eq!(third.id, first.id);

    gate.add_permits(1);
    let ended = harness.service.wait(IOS).await.unwrap();
    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    assert_eq!(harness.provider.runs(), [Download, Install, CreateDevice]);
}

#[tokio::test]
async fn another_request_is_refused_while_a_job_runs_and_the_same_one_joins() {
    let harness = harness();
    let gate = Arc::new(Semaphore::new(0));
    harness.provider.set_script(gated(&gate));
    let build = |build: &str| PlatformSetupStart { build: Some(build.to_owned()), ..confirmed() };
    let first = harness.service.start(build("24A100")).await.unwrap();

    let same = harness.service.start(build("24A100")).await.unwrap();
    assert_eq!(same.id, first.id);

    let other = refusal(harness.service.start(build("24B200")).await);
    assert_eq!(other.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(other.detail_value("reason"), Some("setup_already_running"));
    let model = PlatformSetupStart { model: Some("iPhone".to_owned()), ..confirmed() };
    let model = refusal(harness.service.start(model).await);
    assert_eq!(model.detail_value("reason"), Some("setup_already_running"));

    gate.add_permits(1);
    harness.service.wait(IOS).await;
    assert_eq!(harness.provider.runs().len(), 3);
}

#[tokio::test]
async fn a_component_the_provider_does_not_support_is_refused_before_any_plan() {
    let harness = harness();
    let start = PlatformSetupStart { components: vec!["platform-tools".to_owned()], ..confirmed() };

    let error = refusal(harness.service.start(start).await);

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("components"), Some("platform-tools"));
    assert!(harness.provider.runs().is_empty());
}

#[tokio::test]
async fn progress_alone_does_not_wake_the_structural_signal_and_a_phase_change_does() {
    let harness = harness();
    let sink = downloading(&harness).await;
    let mut structural = harness.service.structural_changes();

    send(&sink, downloaded(500, 1_000));
    assert_eq!(harness.job().await.unwrap().bytes_done, Some(500));
    assert!(structural.next().now_or_never().is_none());

    harness.service.cancel(IOS).await;
    assert!(structural.next().now_or_never().is_some());
}

#[tokio::test]
async fn without_confirmation_nothing_runs_and_the_refusal_carries_the_plan() {
    let harness = harness();

    let error = refusal(harness.service.start(unconfirmed()).await);

    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("steps"), Some("download,install,create_device"));
    assert_eq!(error.detail_value("downloadBytes"), Some("1000"));
    assert!(harness.provider.runs().is_empty());
    assert_eq!(harness.job().await, None);
}

#[tokio::test]
async fn a_short_disk_refuses_with_the_numbers_before_asking_for_confirmation() {
    let block = PlatformSetupBlock::InsufficientDisk { need_bytes: 20_000_000_000, free_bytes: 5_000_000_000 };
    let planned = harness_with(missing_entry(Some(block), None));
    let blocked = refusal(planned.service.start(unconfirmed()).await);
    assert_eq!(blocked.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(blocked.detail_value("reason"), Some("insufficient_disk_space"));
    assert_eq!(blocked.detail_value("needBytes"), Some("20000000000"));

    let live =
        harness_in(Arc::new(tempfile::tempdir().unwrap()), missing_entry(None, Some(20_000_000_000)), 5_000_000_000);
    let short = refusal(live.service.start(confirmed()).await);
    assert_eq!(short.detail_value("reason"), Some("insufficient_disk_space"));
    assert_eq!(short.detail_value("needBytes"), Some("20000000000"));
    assert_eq!(short.detail_value("freeBytes"), Some("5000000000"));
    assert!(live.provider.runs().is_empty());
}

#[tokio::test]
async fn a_blocked_toolchain_refuses_and_a_ready_platform_has_nothing_to_set_up() {
    let block = PlatformSetupBlock::Toolchain { reason: PlatformSetupReason::XcodeNotInstalled };
    let toolchain = harness_with(missing_entry(Some(block), None));
    let blocked = refusal(toolchain.service.start(confirmed()).await);
    assert_eq!(blocked.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(blocked.detail_value("reason"), Some("xcode_not_installed"));

    let ready = harness_with(ready_entry());
    let nothing = refusal(ready.service.start(confirmed()).await);
    assert_eq!(nothing.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn steps_run_in_order_each_in_its_phase_and_the_build_and_model_reach_the_provider() {
    let harness = harness();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let (service, recorded) = (harness.service.clone(), seen.clone());
    harness.provider.set_script(Arc::new(move |kind, _, report| {
        let (service, seen) = (service.clone(), recorded.clone());
        Box::pin(async move {
            let phase = job_of(&service).await.map_or("none", |job| job.phase.as_str());
            lock(&seen).push(format!("{}:{phase}", kind.as_str()));
            if kind == Download {
                report(downloaded(100, 1_000));
                let job = job_of(&service).await.unwrap();
                assert_eq!(job.phase, PlatformSetupPhase::Downloading);
                assert_eq!(job.bytes_total, Some(1_000));
                lock(&seen).push(format!("downloading:{}", job.bytes_done.unwrap_or(-1)));
            }
            Ok(())
        })
    }));
    let start =
        PlatformSetupStart { build: Some("24B114".to_owned()), model: Some("type-id".to_owned()), ..confirmed() };

    let started = harness.service.start(start).await.unwrap();
    assert_eq!(started.steps, [Download, Install, CreateDevice]);
    let ended = harness.service.wait(IOS).await.unwrap();

    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    assert_eq!(*lock(&seen), ["download:preparing", "downloading:100", "install:installing", "create_device:creating"]);
    assert_eq!(harness.provider.inputs()[0].build.as_deref(), Some("24B114"));
    assert_eq!(harness.provider.inputs()[0].device_type_id.as_deref(), Some("type-id"));
}

#[tokio::test]
async fn cancel_ends_the_job_as_cancelled_and_keeps_it_in_the_snapshot() {
    let harness = harness();
    downloading(&harness).await;

    let ended = harness.service.cancel(IOS).await.unwrap();

    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Cancelled {}));
    assert_eq!(harness.job().await.unwrap().outcome, Some(PlatformSetupOutcome::Cancelled {}));
    assert_eq!(harness.service.cancel(IOS).await, None);
    assert_eq!(harness.provider.runs(), [Download]);
    // The person's Cancel drops the partial download; nothing else does.
    assert_eq!(*lock(&harness.provider.discards), 1);
}

#[tokio::test]
async fn a_failure_keeps_its_class_and_counts_until_a_success() {
    let harness = harness();
    let failure = Arc::new(Mutex::new(Some(PlatformSetupFailureClass::Network)));
    let next = failure.clone();
    harness.provider.set_script(Arc::new(move |kind, _, _| {
        let failure = *lock(&next);
        Box::pin(async move {
            match failure.filter(|_| kind == Download) {
                Some(class) => Err(PlatformSetupRunError::failed(class, "offline").into()),
                None => Ok(()),
            }
        })
    }));
    let failed = |class| Some(PlatformSetupOutcome::Failed { class });
    let run = async || {
        harness.service.start(confirmed()).await.unwrap();
        harness.service.wait(IOS).await.unwrap()
    };

    let ended = run().await;
    assert_eq!((ended.outcome, ended.consecutive_failures), (failed(PlatformSetupFailureClass::Network), 1));

    *lock(&failure) = Some(PlatformSetupFailureClass::Server);
    let ended = run().await;
    assert_eq!((ended.outcome, ended.consecutive_failures), (failed(PlatformSetupFailureClass::Server), 2));

    *lock(&failure) = None;
    let ended = run().await;
    assert_eq!((ended.outcome, ended.consecutive_failures), (Some(PlatformSetupOutcome::Succeeded {}), 0));
}

#[tokio::test]
async fn a_finished_job_stays_until_detection_reports_ready() {
    let harness = harness();
    harness.service.start(confirmed()).await.unwrap();
    let ended = harness.service.wait(IOS).await.unwrap();
    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    assert!(harness.job().await.is_some());

    *lock(&harness.provider.entry) = ready_entry();
    harness.service.detect().await;

    assert_eq!(harness.job().await, None);
}

#[tokio::test]
async fn thirty_seconds_without_bytes_is_stalled_and_bytes_bring_it_back() {
    let harness = harness();
    let sink = downloading(&harness).await;

    harness.clock.advance(29);
    harness.service.evaluate_watchdog(IOS);
    assert_eq!(harness.job().await.unwrap().phase, PlatformSetupPhase::Downloading);

    harness.clock.advance(2);
    harness.service.evaluate_watchdog(IOS);
    assert_eq!(harness.job().await.unwrap().phase, PlatformSetupPhase::Stalled);

    send(&sink, downloaded(200, 1_000));
    let job = harness.job().await.unwrap();
    assert_eq!((job.phase, job.bytes_done), (PlatformSetupPhase::Downloading, Some(200)));
    harness.service.cancel(IOS).await;
}

#[tokio::test]
async fn five_minutes_stalled_fails_the_job_as_a_timeout() {
    let harness = harness();
    downloading(&harness).await;

    harness.clock.advance(31);
    harness.service.evaluate_watchdog(IOS);
    assert_eq!(harness.job().await.unwrap().phase, PlatformSetupPhase::Stalled);
    harness.clock.advance(5 * 60);
    harness.service.evaluate_watchdog(IOS);

    let ended = harness.service.wait(IOS).await.unwrap();
    let timeout = PlatformSetupOutcome::Failed { class: PlatformSetupFailureClass::Timeout };
    assert_eq!((ended.outcome, ended.consecutive_failures), (Some(timeout), 1));
}

#[tokio::test]
async fn without_network_the_job_waits_resumes_and_fails_after_ten_minutes() {
    let harness = harness();
    downloading(&harness).await;

    // Through the monitor stream.
    harness.network.set(false);
    wait_until!(harness.job().await.unwrap().phase == PlatformSetupPhase::WaitingNetwork);
    harness.network.set(true);
    wait_until!(harness.job().await.unwrap().phase == PlatformSetupPhase::Downloading);

    harness.service.network_changed(false);
    assert_eq!(harness.job().await.unwrap().phase, PlatformSetupPhase::WaitingNetwork);
    harness.clock.advance(9 * 60);
    harness.service.evaluate_watchdog(IOS);
    assert_eq!(harness.job().await.unwrap().phase, PlatformSetupPhase::WaitingNetwork);
    harness.clock.advance(61);
    harness.service.evaluate_watchdog(IOS);

    let ended = harness.service.wait(IOS).await.unwrap();
    let network = PlatformSetupOutcome::Failed { class: PlatformSetupFailureClass::Network };
    assert_eq!(ended.outcome, Some(network));
}

#[tokio::test]
async fn the_rate_appears_only_after_a_ten_second_window() {
    let harness = harness();
    let sink = downloading(&harness).await;

    harness.clock.advance(5);
    send(&sink, downloaded(600, 1_000));
    let job = harness.job().await.unwrap();
    assert_eq!((job.bytes_done, job.bytes_per_second), (Some(600), None));

    harness.clock.advance(5);
    send(&sink, downloaded(1_100, 2_000));
    let job = harness.job().await.unwrap();
    assert_eq!((job.bytes_done, job.bytes_per_second), (Some(1_100), Some(100.0)));
    harness.service.cancel(IOS).await;
}

fn store(directory: &Path) -> PlatformSetupJobStore {
    PlatformSetupJobStore::new(directory)
}

#[tokio::test]
async fn a_job_found_running_after_a_restart_is_interrupted() {
    let directory = Arc::new(tempfile::tempdir().unwrap());
    let mut running = PlatformSetupJobState::new(
        "old",
        IOS,
        vec![Download],
        PlatformSetupPhase::Downloading,
        start_date(),
        start_date(),
    );
    running.bytes_done = Some(5);
    running.bytes_total = Some(10);
    running.bytes_per_second = Some(3.0);
    running.consecutive_failures = 2;
    store(directory.path()).save(&[running]).unwrap();

    let reloaded = store(directory.path()).load();
    assert_eq!(reloaded.len(), 1);
    assert_eq!(reloaded[0].outcome, Some(PlatformSetupOutcome::Interrupted {}));
    assert_eq!(reloaded[0].consecutive_failures, 2);
    assert_eq!(reloaded[0].bytes_per_second, None);

    // Written back: a third process sees it as already terminal, and through the service.
    let harness = harness_in(directory, missing_entry(None, None), 100_000_000_000);
    let job = harness.job().await.unwrap();
    assert_eq!((job.id.as_str(), job.outcome), ("old", Some(PlatformSetupOutcome::Interrupted {})));
    // The next start carries the failure count forward; this one succeeds, which resets it.
    harness.service.start(confirmed()).await.unwrap();
    assert_eq!(harness.service.wait(IOS).await.unwrap().consecutive_failures, 0);
}

#[tokio::test]
async fn a_shutdown_interrupts_live_jobs_and_refuses_new_ones() {
    let harness = harness();
    downloading(&harness).await;

    harness.service.cancel_all_for_shutdown().await;

    assert_eq!(harness.job().await.unwrap().outcome, Some(PlatformSetupOutcome::Interrupted {}));
    // A quit keeps the partial download for the next start.
    assert_eq!(*lock(&harness.provider.discards), 0);
    let stored = store(harness.directory.path()).load();
    assert_eq!(stored[0].outcome, Some(PlatformSetupOutcome::Interrupted {}));
    let error = refusal(harness.service.start(confirmed()).await);
    assert_eq!(error.code, TrailErrorCode::DaemonUnavailable);
}

#[tokio::test]
async fn a_start_wakes_observers() {
    let harness = harness();
    let mut changes = harness.service.changes();

    downloading(&harness).await;

    assert!(changes.next().now_or_never().is_some());
    harness.service.cancel(IOS).await;
}

fn component_entry(licenses: Vec<PlatformSetupLicense>, blocked: Option<PlatformSetupBlock>) -> PlatformSetupEntry {
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.reason = Some(PlatformSetupReason::ToolsMissing);
    let mut download = step(Download);
    download.download_bytes = Some(1_000);
    download.blocked_by = blocked;
    download.component = Some("platform-tools".to_owned());
    let mut install = step(Install);
    install.component = Some("system-images;android-36".to_owned());
    entry.plan = vec![download, install, step(CreateDevice)];
    entry.licenses = licenses;
    entry
}

fn license(id: &str, accepted: bool) -> PlatformSetupLicense {
    PlatformSetupLicense { id: id.to_owned(), accepted }
}

#[tokio::test]
async fn licenses_refuse_after_the_blocks_and_before_confirmation() {
    let licenses = vec![
        license("android-sdk-license", false),
        license("android-sdk-preview-license", false),
        license("already", true),
    ];
    let both = ["android-sdk-license".to_owned(), "android-sdk-preview-license".to_owned()];
    let harness = harness_with(component_entry(licenses.clone(), None));
    // Not confirmed either: the license refusal wins over `confirmation_required`.
    let error = refusal(harness.service.start(unconfirmed()).await);
    assert_eq!(error.code, TrailErrorCode::LicenseRequired);
    assert_eq!(error.detail_value("licenses"), Some("android-sdk-license,android-sdk-preview-license"));
    assert!(harness.provider.runs().is_empty());

    let start = PlatformSetupStart { accepted_licenses: both[..1].to_vec(), ..confirmed() };
    let partial = refusal(harness.service.start(start).await);
    assert_eq!(partial.code, TrailErrorCode::LicenseRequired);
    assert_eq!(partial.detail_value("licenses"), Some("android-sdk-preview-license"));

    // A block outranks a missing license.
    let block = PlatformSetupBlock::Toolchain { reason: PlatformSetupReason::ToolsMissing };
    let blocked = harness_with(component_entry(licenses, Some(block)));
    let blocked_error = refusal(blocked.service.start(confirmed()).await);
    assert_eq!(blocked_error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(blocked_error.detail_value("reason"), Some("tools_missing"));

    let start =
        PlatformSetupStart { accepted_licenses: both.to_vec(), system_version: Some("36".to_owned()), ..confirmed() };
    harness.service.start(start).await.unwrap();
    let ended = harness.service.wait(IOS).await.unwrap();
    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    assert_eq!(harness.provider.inputs()[0].accepted_licenses, both);
    assert_eq!(harness.provider.inputs()[0].system_version.as_deref(), Some("36"));
}

#[tokio::test]
async fn each_step_hands_its_component_over_and_the_job_reports_the_running_step() {
    let harness = harness_with(component_entry(Vec::new(), None));
    let indexes = Arc::new(Mutex::new(Vec::new()));
    let (service, recorded) = (harness.service.clone(), indexes.clone());
    harness.provider.set_script(Arc::new(move |_, _, _| {
        let (service, indexes) = (service.clone(), recorded.clone());
        Box::pin(async move {
            let index = job_of(&service).await.and_then(|job| job.step_index);
            lock(&indexes).push(index);
            Ok(())
        })
    }));

    let started = harness.service.start(confirmed()).await.unwrap();
    assert_eq!(started.steps, [Download, Install, CreateDevice]);
    let ended = harness.service.wait(IOS).await.unwrap();

    assert_eq!(ended.outcome, Some(PlatformSetupOutcome::Succeeded {}));
    let components: Vec<Option<String>> = harness.provider.inputs().into_iter().map(|input| input.component).collect();
    assert_eq!(components, [Some("platform-tools".to_owned()), Some("system-images;android-36".to_owned()), None]);
    assert_eq!(*lock(&indexes), [Some(0), Some(1), Some(2)]);
}

#[tokio::test]
async fn a_device_in_use_refuses_naming_the_device() {
    let block = PlatformSetupBlock::DeviceInUse { device_id: "android:emulator-5554".to_owned() };
    let harness = harness_with(component_entry(Vec::new(), Some(block)));

    let error = refusal(harness.service.start(confirmed()).await);

    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert_eq!(error.detail_value("deviceId"), Some("android:emulator-5554"));
    assert!(harness.provider.runs().is_empty());
}

#[tokio::test]
async fn a_resumed_download_marks_the_job_resumable() {
    let plain = harness();
    plain.service.start(confirmed()).await.unwrap();
    let ended = plain.service.wait(IOS).await.unwrap();
    assert_eq!((ended.resumable, ended.bytes_resumed_from), (false, None));

    let harness = harness();
    let mut resumed = downloaded(600, 1_000);
    resumed.resumed_from_bytes = Some(500);
    let (script, sink) = holding(resumed);
    harness.provider.set_script(script);
    harness.service.start(confirmed()).await.unwrap();
    wait_until!(lock(&sink).is_some());

    let job = harness.job().await.unwrap();
    assert_eq!((job.bytes_done, job.bytes_resumed_from, job.resumable), (Some(600), Some(500), true));
    harness.service.cancel(IOS).await;
}

#[tokio::test]
async fn a_license_the_provider_does_not_list_is_not_found() {
    let harness = harness();

    let error = refusal(harness.service.license_text(IOS, "x").await);
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    let unknown = refusal(harness.service.license_text(DevicePlatform::Android, "x").await);
    assert_eq!(unknown.code, TrailErrorCode::CapabilityUnavailable);
}

#[test]
fn the_summary_names_the_download_and_peak_or_the_device_created() {
    let mut download = step(Download);
    download.download_bytes = Some(8_321_588_736);
    download.peak_disk_bytes = Some(11_153_747_609);
    let plan = [download, step(Install), step(CreateDevice)];

    assert_eq!(
        PlatformSetupService::confirmation_summary(&plan, IOS, None),
        "Setting up iOS downloads 8.3 GB and needs 11 GB free while installing."
    );
    assert_eq!(
        PlatformSetupService::confirmation_summary(&[step(CreateDevice)], IOS, Some("iPhone 18 Pro")),
        "Setting up iOS creates a simulator: iPhone 18 Pro."
    );
    let of_apple = |kind, download_bytes| PlatformSetupStep {
        download_bytes,
        component: Some("apple-usb-service".to_owned()),
        ..step(kind)
    };
    assert_eq!(
        PlatformSetupService::confirmation_summary(
            &[of_apple(Download, Some(203_000_000)), of_apple(Install, None)],
            IOS,
            None
        ),
        "Setting up iOS downloads 203 MB from Apple and installs Apple Mobile Device Support. Windows may ask for an administrator."
    );
    assert_eq!(
        PlatformSetupService::confirmation_summary(&[of_apple(Install, None)], IOS, None),
        "Setting up iOS starts Apple Mobile Device Service. Windows may ask for an administrator."
    );
}

#[tokio::test]
async fn a_model_the_planned_system_does_not_run_is_refused_with_the_ones_it_runs() {
    let mut entry = missing_entry(None, None);
    entry.system = Some(PlatformSystemFact {
        name: "iOS".to_owned(),
        version: "26.4".to_owned(),
        build: Some("23E246".to_owned()),
        installed: false,
    });
    let model = |id: &str, name: &str| PlatformSetupModel { id: id.to_owned(), name: name.to_owned() };
    let mut system = PlatformSetupSystem::new("26.4", false);
    system.build = Some("23E246".to_owned());
    system.model_ids = Some(vec!["old".to_owned()]);
    entry.catalog =
        Some(PlatformSetupCatalog { models: vec![model("new", "New"), model("old", "Old")], systems: vec![system] });
    let harness = harness_with(entry);
    let start = |model: &str| PlatformSetupStart { model: Some(model.to_owned()), ..confirmed() };

    let refused = refusal(harness.service.start(start("new")).await);
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.detail_value("supportedModels"), Some("old"));
    assert!(harness.service.start(start("old")).await.is_ok());
}

#[tokio::test]
async fn a_ready_platform_does_not_hide_why_its_component_failed() {
    let root = TempDir::new().unwrap();
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.plan.push(step(Download));
    let mut extra = FakeProvider::new(entry);
    Arc::get_mut(&mut extra).unwrap().optional = true;
    extra.set_script(Arc::new(|_, _, _| {
        Box::pin(async { Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No package.").into()) })
    }));
    let mut config = PlatformSetupServiceConfiguration::new(root.path());
    config.providers = vec![FakeProvider::new(ready_entry()), extra];
    let service = PlatformSetupService::new(config);
    service.start(PlatformSetupStart { components: vec!["app-instance".into()], ..confirmed() }).await.unwrap();
    wait_until!(component_job(&service).await.is_some_and(|job| job.outcome.is_some()));
    let mut platform = service.detect().await.platforms.remove(0);
    assert_eq!(platform.status, PlatformSetupStatus::Ready);
    assert_eq!(platform.job, None);
    let job = platform.component_jobs.pop().unwrap();
    assert_eq!(job.component.as_deref(), Some("app-instance"));
    assert!(matches!(job.outcome, Some(PlatformSetupOutcome::Failed { .. })));
}

#[tokio::test]
async fn a_component_and_its_platform_run_fail_and_cancel_apart() {
    let root = TempDir::new().unwrap();
    let main = FakeProvider::new(missing_entry(None, None));
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.plan.push(step(Download));
    let mut extra = FakeProvider::new(entry);
    Arc::get_mut(&mut extra).unwrap().optional = true;
    let configuration = || {
        let mut config = PlatformSetupServiceConfiguration::new(root.path());
        config.providers = vec![main.clone(), extra.clone()];
        config
    };
    let service = PlatformSetupService::new(configuration());
    let engine = PlatformSetupTarget { platform: IOS, component: Some("app-instance".into()) };

    main.set_script(Arc::new(|_, _, _| {
        Box::pin(async { Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No system.").into()) })
    }));
    service.start(confirmed()).await.unwrap();
    let failed = service.wait(IOS).await.unwrap();
    assert_eq!(failed.consecutive_failures, 1);

    let installed = Arc::new(Semaphore::new(0));
    extra.set_script(gated(&installed));
    let installing =
        service.start(PlatformSetupStart { components: vec!["app-instance".into()], ..confirmed() }).await.unwrap();
    assert_eq!(installing.consecutive_failures, 0);
    assert_eq!(job_of(&service).await, Some(failed));

    main.set_script(gated(&Arc::new(Semaphore::new(0))));
    let second = service.start(confirmed()).await.unwrap();
    assert_eq!(second.consecutive_failures, 1);
    let cancelled = service.cancel(IOS).await.unwrap();
    assert_eq!((&cancelled.id, cancelled.outcome), (&second.id, Some(PlatformSetupOutcome::Cancelled {})));
    let running = component_job(&service).await.unwrap();
    assert_eq!((&running.id, running.outcome), (&installing.id, None));

    installed.add_permits(1);
    assert_eq!(service.wait(engine.clone()).await.unwrap().outcome, Some(PlatformSetupOutcome::Succeeded {}));
    assert_eq!(service.cancel(engine).await, None);

    let again = PlatformSetupService::new(configuration());
    assert_eq!(job_of(&again).await.unwrap().id, cancelled.id);
    assert_eq!(component_job(&again).await.unwrap().id, installing.id);
}

#[tokio::test]
async fn a_component_is_installed_by_the_time_its_job_ends() {
    let root = TempDir::new().unwrap();
    let component = |installed| trail_device::PlatformComponentFact {
        id: "app-instance".into(),
        installed,
        version: None,
        path: None,
        distribution: None,
    };
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.components.push(component(false));
    entry.plan.push(step(Download));
    let mut extra = FakeProvider::new(entry);
    Arc::get_mut(&mut extra).unwrap().optional = true;
    let installing = Arc::downgrade(&extra);
    extra.set_script(Arc::new(move |_, _, _| {
        lock(&installing.upgrade().unwrap().entry).components = vec![component(true)];
        Box::pin(async { Ok(()) })
    }));
    let mut config = PlatformSetupServiceConfiguration::new(root.path());
    config.providers = vec![FakeProvider::new(ready_entry()), extra];
    let service = PlatformSetupService::new(config);
    let mut changes = service.changes();
    service.start(PlatformSetupStart { components: vec!["app-instance".into()], ..confirmed() }).await.unwrap();
    while changes.next().await.is_some() {
        let platform = service.snapshot().await.platforms.remove(0);
        if platform.component_jobs.iter().any(|job| job.outcome.is_some()) {
            assert!(platform.components[0].installed);
            return;
        }
    }
}

#[tokio::test]
async fn optional_setup_has_its_own_license_and_never_runs_the_device_plan() {
    let root = TempDir::new().unwrap();
    let main = FakeProvider::new(missing_entry(None, None));
    let mut entry = PlatformSetupEntry::new(IOS, PlatformSetupStatus::NeedsAction);
    entry.components.push(trail_device::PlatformComponentFact {
        id: "app-instance".into(),
        installed: false,
        version: None,
        path: None,
        distribution: None,
    });
    entry.licenses.push(PlatformSetupLicense { id: "package-license".into(), accepted: false });
    let mut download = step(Download);
    download.component = Some("app-instance".into());
    entry.plan.push(download);
    let mut extra = FakeProvider::new(entry);
    Arc::get_mut(&mut extra).unwrap().optional = true;
    let mut config = PlatformSetupServiceConfiguration::new(root.path());
    config.providers = vec![main.clone(), extra.clone()];
    let service = PlatformSetupService::new(config);
    let snapshot = service.snapshot().await;
    let platform = &snapshot.platforms[0];
    assert!(platform.licenses.is_empty());
    assert_eq!(platform.plan, missing_entry(None, None).plan);
    assert_eq!(platform.components[0].id, "app-instance");
    let mut request = PlatformSetupStart { components: vec!["app-instance".into()], ..confirmed() };
    let refusal = service.start(request.clone()).await.unwrap_err();
    assert_eq!(refusal.detail_value("licenses"), Some("package-license"));
    request.accepted_licenses.push("package-license".into());
    request.confirm = false;
    assert_eq!(service.start(request.clone()).await.unwrap_err().code, TrailErrorCode::ConfirmationRequired);
    assert!(extra.runs().is_empty());
    request.confirm = true;
    let mut mixed = request.clone();
    mixed.components.push("platform-tools".into());
    assert_eq!(service.start(mixed).await.unwrap_err().code, TrailErrorCode::InvalidArgument);
    let job = service.start(request).await.unwrap();
    assert_eq!((job.steps.as_slice(), job.component.as_deref()), ([Download].as_slice(), Some("app-instance")));
    wait_until!(component_job(&service).await.is_some_and(|job| job.outcome.is_some()));
    assert_eq!(extra.runs(), [Download]);
    assert!(main.runs().is_empty());
    assert_eq!(service.snapshot().await.platforms[0].plan, platform.plan);
}
