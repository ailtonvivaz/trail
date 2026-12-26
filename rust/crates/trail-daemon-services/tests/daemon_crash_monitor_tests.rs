use std::future::Future;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::{oneshot, watch};
use trail_application::InstalledApplication;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_daemon_services::{DaemonCrashFilter, DaemonCrashGuardedOutcome, DaemonCrashMonitor, DaemonCrashStore};
use trail_diagnostics::{
    CrashApplicationInfo, CrashAssemblerConfiguration, CrashAttachment, CrashCompleteness, CrashDiscovery,
    CrashEvidence, CrashEvidenceProvider, CrashEvidenceSubscription, CrashException, CrashFrame, CrashKind,
    CrashLogSignal, CrashPendingReason, CrashProcessExit, CrashProcessRole, CrashProcessStart, CrashReport,
    CrashSource, CrashSourceKind, CrashSystemReport, CrashThread, CrashWatchTarget, JavaScriptStackFrame,
};
use trail_session::PassiveSessionAccess;

const APP: &str = "com.example.app";
const APP_NAME: &str = "Example App";

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "00008150-001A2B3C4D5E6F70").unwrap()
}

type Sender = EventSender<TrailResult<CrashEvidence>>;

/// A platform whose evidence the test sends by hand.
#[derive(Default)]
struct FakeProvider {
    sender: Mutex<Option<Sender>>,
    watching: watch::Sender<bool>,
    sent: AtomicU64,
    history: Vec<CrashSystemReport>,
}

impl FakeProvider {
    fn send(&self, evidence: CrashEvidence) {
        if let Some(sender) = self.sender.lock().unwrap().as_ref() {
            self.sent.fetch_add(1, Ordering::SeqCst);
            let _ = sender.send(Ok(evidence));
        }
    }

    async fn wait_until_watching(&self) {
        self.watching.subscribe().wait_for(|watching| *watching).await.unwrap();
    }
}

#[async_trait]
impl CrashEvidenceProvider<PassiveSessionAccess> for FakeProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn watch(&self, _: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<CrashEvidenceSubscription> {
        let (sender, events) = event_stream(Buffering::Unbounded);
        *self.sender.lock().unwrap() = Some(sender);
        self.watching.send_replace(true);
        Ok(CrashEvidenceSubscription::new(events, || async {}))
    }

    async fn history(&self, _: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Vec<CrashSystemReport>> {
        Ok(self.history.clone())
    }
}

/// What the installed-apps lookup answers, and how many times it was asked.
#[derive(Clone, Default)]
struct Lookup {
    installed: Vec<InstalledApplication>,
    reads: Arc<watch::Sender<u64>>,
}

impl Lookup {
    fn answering(installed: InstalledApplication) -> Self {
        Self { installed: vec![installed], reads: Arc::default() }
    }

    async fn wait_for(&self, count: u64) {
        self.reads.subscribe().wait_for(|reads| *reads >= count).await.unwrap();
    }
}

/// The host's clock, moved by hand.
#[derive(Clone, Default)]
struct Offset(Arc<AtomicU64>);

impl Offset {
    fn advance(&self, seconds: u64) {
        self.0.fetch_add(seconds, Ordering::SeqCst);
    }

    fn now(&self) -> SystemTime {
        SystemTime::now() + Duration::from_secs(self.0.load(Ordering::SeqCst))
    }
}

struct Fixture {
    _directory: TempDir,
    store: DaemonCrashStore,
    provider: Arc<FakeProvider>,
    monitor: Arc<DaemonCrashMonitor>,
    grace: Arc<FakeRuntimeClock>,
    offset: Offset,
    lookup: Lookup,
}

impl Fixture {
    fn unwatched(history: Vec<CrashSystemReport>, lookup: Lookup, deadline: Option<Duration>) -> Self {
        let directory = TempDir::new().unwrap();
        let store = DaemonCrashStore::new(directory.path());
        let provider = Arc::new(FakeProvider { history, ..Default::default() });
        // Advanced only by a test, so a grace that should not start leaves no pending sleep.
        let grace = Arc::new(FakeRuntimeClock::new(0));
        let offset = Offset::default();
        let mut configuration = CrashAssemblerConfiguration::default();
        if let Some(deadline) = deadline {
            configuration.report_deadline = deadline;
        }
        let (asked, now) = (lookup.clone(), offset.clone());
        let monitor = Arc::new(DaemonCrashMonitor::with(
            store.clone(),
            vec![provider.clone()],
            Arc::new(move |_| {
                asked.reads.send_modify(|reads| *reads += 1);
                let installed = asked.installed.clone();
                Box::pin(async move { installed })
            }),
            configuration,
            move || now.now(),
            grace.clone(),
            None,
        ));
        Self { _directory: directory, store, provider, monitor, grace, offset, lookup }
    }

    async fn with(history: Vec<CrashSystemReport>, lookup: Lookup, deadline: Option<Duration>) -> Self {
        let fixture = Self::unwatched(history, lookup, deadline);
        fixture.monitor.watch(&device());
        fixture.provider.wait_until_watching().await;
        fixture
    }

    async fn started() -> Self {
        Self::with(Vec::new(), Lookup::default(), None).await
    }

    fn send(&self, evidence: CrashEvidence) {
        self.provider.send(evidence);
    }

    /// Returns once the monitor has taken in everything the provider sent (and the history).
    async fn settle(&self) {
        let handed = self.provider.sent.load(Ordering::SeqCst) + self.provider.history.len() as u64;
        self.monitor.wait_until_ingested(handed).await;
    }

    fn reports(&self) -> Vec<CrashReport> {
        self.store.reports(&DaemonCrashFilter::default())
    }

    /// A process's own crash log and its exit: one live crash.
    async fn crash(&self) {
        self.send(signal(42, APP));
        self.send(exit(42, APP));
        self.settle().await;
    }

    async fn guard<T: DaemonCrashGuardedOutcome>(
        &self,
        application_id: Option<&str>,
        operation: impl Future<Output = T>,
    ) -> TrailResult<T> {
        let operation = async { Ok(operation.await) };
        self.monitor.guard_action(&device(), application_id, false, operation).await
    }

    /// Starts an action that never ends on its own and returns once it runs.
    async fn running(&self, application_id: Option<&'static str>) -> tokio::task::JoinHandle<TrailResult<()>> {
        let monitor = self.monitor.clone();
        let (fired, running) = oneshot::channel();
        let action = tokio::spawn(async move {
            let operation = async {
                fired.send(()).unwrap();
                std::future::pending::<TrailResult<()>>().await
            };
            monitor.guard_action(&device(), application_id, false, operation).await
        });
        running.await.unwrap();
        action
    }
}

fn source(kind: CrashSourceKind, reference: &str, at: SystemTime) -> CrashSource {
    CrashSource::new(kind, Some(reference.to_owned()), None, None, at, None)
}

fn process(pid: i32, app: Option<&str>, at: SystemTime) -> CrashProcessExit {
    let reference = format!("pid {pid}");
    let exit_source = source(CrashSourceKind::ProcessExit, &reference, at);
    CrashProcessExit::new(pid, app.map(str::to_owned), app.unwrap_or("?"), at, exit_source, None, None)
}

fn exit(pid: i32, app: &str) -> CrashEvidence {
    CrashEvidence::ProcessExited(process(pid, Some(app), SystemTime::now()))
}

fn ended(pid: i32, app: Option<&str>, at: SystemTime) -> CrashEvidence {
    CrashEvidence::ProcessEnded(process(pid, app, at))
}

/// The process's own crash log: the evidence that makes its exit a crash.
fn signal(pid: i32, app: &str) -> CrashEvidence {
    let now = SystemTime::now();
    let log = source(CrashSourceKind::ProcessLog, "log", now);
    let mut signal = CrashLogSignal::new(Some(pid), now, CrashKind::SwiftFatal, log);
    signal.application_id = Some(app.to_owned());
    signal.process_name = Some(APP_NAME.to_owned());
    signal.message = Some("CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal".to_owned());
    CrashEvidence::LogSignal(signal)
}

fn started(pid: i32, at: SystemTime) -> CrashEvidence {
    CrashEvidence::ProcessStarted(CrashProcessStart::new(pid, Some(APP.to_owned()), APP, at))
}

fn system_report(id: &str, pid: i32, at: SystemTime) -> CrashSystemReport {
    let mut report = CrashSystemReport::new(
        id,
        Some(pid),
        APP_NAME,
        Some(APP.to_owned()),
        CrashProcessRole::Application,
        at,
        CrashKind::Signal,
        source(CrashSourceKind::SystemReport, &format!("/tmp/{id}.ips"), at),
    );
    let (exception_type, signal) = ("EXC_BREAKPOINT".to_owned(), "SIGTRAP".to_owned());
    report.exception = Some(CrashException::new(Some(exception_type), Some(signal), None, None, None));
    report.attachment = Some(CrashAttachment::Contents { name: format!("{id}.ips"), data: b"raw".to_vec() });
    report
}

fn live(id: &str) -> CrashEvidence {
    CrashEvidence::SystemReport(Box::new(system_report(id, 42, SystemTime::now())), CrashDiscovery::Live)
}

fn anr(id: &str, occurred_at: SystemTime) -> CrashEvidence {
    let mut report = system_report(id, 42, occurred_at);
    report.kind = CrashKind::Anr;
    report.exception = None;
    report.attachment = None;
    report.message = Some("Input dispatching timed out".to_owned());
    report.source = source(CrashSourceKind::Dropbox, id, SystemTime::now());
    CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::Live)
}

fn detail(error: &TrailError, key: &str) -> Option<String> {
    error.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.clone())
}

fn assert_crashed(error: &TrailError, before_request: &str) {
    assert_eq!(error.code, TrailErrorCode::ApplicationCrashed);
    assert!(detail(error, "crashId").is_some());
    assert_eq!(detail(error, "crashOccurredBeforeRequest").as_deref(), Some(before_request));
}

struct LostSight(bool);

impl DaemonCrashGuardedOutcome for LostSight {
    fn lost_sight_of_application(&self) -> bool {
        self.0
    }
}

const NANOSECONDS: u64 = 1_000_000_000;

#[tokio::test]
async fn crash_capture_watches_exactly_the_devices_it_is_given() {
    let fixture = Fixture::unwatched(Vec::new(), Lookup::default(), None);

    fixture.monitor.watch_only(&Default::default());
    assert!(!*fixture.provider.watching.borrow());

    fixture.monitor.watch_only(&[device()].into());
    fixture.provider.wait_until_watching().await;
    fixture.lookup.wait_for(1).await;
    assert_eq!(*fixture.lookup.reads.borrow(), 1);
    fixture.monitor.shutdown();
}

#[tokio::test]
async fn an_apps_version_is_read_once_per_opening_of_the_app() {
    let fixture = Fixture::started().await;
    fixture.lookup.wait_for(1).await;

    fixture.send(started(50, SystemTime::now()));
    fixture.lookup.wait_for(2).await;
    // Another process of the same running app: nothing to read.
    fixture.offset.advance(30);
    fixture.send(started(51, SystemTime::now()));
    fixture.settle().await;
    fixture.send(exit(51, APP));
    fixture.offset.advance(30);
    fixture.send(started(52, SystemTime::now()));
    fixture.lookup.wait_for(3).await;
    fixture.settle().await;

    assert_eq!(*fixture.lookup.reads.borrow(), 3);
}

#[tokio::test]
async fn a_provisional_crash_says_its_report_was_not_found_at_its_own_deadline() {
    let fixture = Fixture::with(Vec::new(), Lookup::default(), Some(Duration::from_millis(300))).await;
    let mut changes = fixture.monitor.observe();
    // The timer slept for the housekeeping interval; the exit brings a nearer deadline.
    fixture.crash().await;
    assert_eq!(fixture.reports().len(), 1);
    assert_eq!(fixture.reports()[0].pending_reason, Some(CrashPendingReason::AwaitingSystemReport));

    while let Some(change) = changes.next().await {
        if change.report().pending_reason == Some(CrashPendingReason::SystemReportNotFound) {
            break;
        }
    }

    assert_eq!(fixture.reports()[0].pending_reason, Some(CrashPendingReason::SystemReportNotFound));
    assert_eq!(fixture.monitor.timer_sleep(&device()), DaemonCrashMonitor::HOUSEKEEPING_INTERVAL);
}

#[tokio::test]
async fn a_live_crash_is_born_with_the_installed_apps_version() {
    let installed =
        InstalledApplication::new(APP, "Sample", false, None, Some("2.3".to_owned()), Some("41".to_owned())).unwrap();
    let fixture = Fixture::with(Vec::new(), Lookup::answering(installed), None).await;
    fixture.lookup.wait_for(1).await;

    fixture.crash().await;

    let crash = fixture.reports().remove(0);
    let expected = CrashApplicationInfo::new(Some("2.3".to_owned()), Some("41".to_owned()));
    assert_eq!(crash.application, Some(expected));
    assert_eq!(crash.completeness, CrashCompleteness::Provisional);
}

#[tokio::test]
async fn history_and_a_live_death_with_its_report_become_crashes_with_the_raw_source_kept() {
    let hour_ago = SystemTime::now() - Duration::from_secs(3_600);
    let fixture = Fixture::with(vec![system_report("OLD", 7, hour_ago)], Lookup::default(), None).await;
    fixture.settle().await;
    assert_eq!(fixture.reports().len(), 1);
    assert_eq!(fixture.reports()[0].discovery, CrashDiscovery::History);

    fixture.crash().await;
    assert_eq!(fixture.reports().len(), 2);
    fixture.send(live("NEW"));
    fixture.settle().await;

    let crash = fixture.reports().remove(0);
    assert_eq!(crash.completeness, CrashCompleteness::Complete);
    assert_eq!(crash.discovery, CrashDiscovery::Live);
    assert_eq!(crash.system_report_id.as_deref(), Some("NEW"));
    let kept = crash.sources.last().unwrap().file.clone().unwrap();
    assert!(fixture.store.folder(&crash.id).join(kept).exists());
}

#[tokio::test]
async fn history_older_than_the_retention_stays_out() {
    let now = SystemTime::now();
    let expired = now - DaemonCrashStore::RETENTION - Duration::from_secs(60);
    let history = vec![system_report("EXPIRED", 5, expired), system_report("RECENT", 6, now - Duration::from_secs(60))];
    let fixture = Fixture::with(history, Lookup::default(), None).await;

    fixture.settle().await;

    let ids: Vec<_> = fixture.reports().into_iter().map(|report| report.system_report_id).collect();
    assert_eq!(ids, [Some("RECENT".to_owned())]);
}

#[tokio::test]
async fn an_action_running_when_the_app_dies_ends_at_once_with_application_crashed() {
    let fixture = Fixture::started().await;
    let action = fixture.running(None).await;

    fixture.send(signal(42, APP));
    fixture.send(exit(42, APP));

    let error = action.await.unwrap().unwrap_err();
    assert_crashed(&error, "false");
    assert_eq!(detail(&error, "crashCompleteness").as_deref(), Some("provisional"));
}

#[tokio::test]
async fn the_confirmed_copy_of_an_end_that_came_before_the_action_does_not_hold_it_back() {
    let fixture = Fixture::started().await;
    let ended_at = SystemTime::now();
    fixture.send(ended(42, Some(APP), ended_at));
    fixture.settle().await;

    let operation = async {
        fixture.send(CrashEvidence::ProcessExited(process(42, Some(APP), ended_at)));
        fixture.settle().await;
    };
    fixture.guard(Some(APP), operation).await.unwrap();

    assert_eq!(fixture.grace.pending_sleeps(), 0);
}

/// Runs `operation` under the guard and steps the death grace to its last nanosecond and past it.
async fn held_for_the_death_grace<T>(fixture: &Fixture, action: impl Future<Output = T>) -> T {
    let grace = async {
        fixture.grace.wait_for_pending_sleeps(1).await;
        fixture.grace.advance_by(2 * NANOSECONDS - 1);
        assert_eq!(fixture.grace.pending_sleeps(), 1);
        fixture.grace.advance_by(1);
    };
    tokio::join!(action, grace).0
}

#[tokio::test]
async fn an_ios_end_with_no_app_read_still_holds_the_action_for_its_evidence() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.send(ended(42, None, SystemTime::now()));
        fixture.settle().await;
    };

    held_for_the_death_grace(&fixture, fixture.guard(Some(APP), operation)).await.unwrap();
}

#[tokio::test]
async fn an_action_whose_app_ended_without_crash_evidence_returns_its_value_after_the_grace() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.send(ended(42, Some(APP), SystemTime::now()));
        fixture.settle().await;
    };
    let action = fixture.guard(Some(APP), operation);

    held_for_the_death_grace(&fixture, action).await.unwrap();
    assert!(fixture.reports().is_empty());
}

#[tokio::test]
async fn an_action_that_finished_while_its_app_died_answers_with_the_crash() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.send(ended(42, Some(APP), SystemTime::now()));
        fixture.settle().await;
    };
    let evidence = async {
        fixture.grace.wait_for_pending_sleeps(1).await;
        fixture.send(exit(42, APP));
        fixture.send(live("SIGSEGV"));
    };

    let (outcome, ()) = tokio::join!(fixture.guard(Some(APP), operation), evidence);

    assert_crashed(&outcome.unwrap_err(), "false");
}

#[tokio::test]
async fn an_action_that_lost_sight_of_its_app_answers_with_the_crash_that_lands_after_it() {
    let fixture = Fixture::started().await;
    let evidence = async {
        fixture.grace.wait_for_pending_sleeps(1).await;
        fixture.send(exit(42, APP));
        fixture.send(live("SEGV"));
    };

    let (outcome, ()) = tokio::join!(fixture.guard(None, async { LostSight(true) }), evidence);

    assert_eq!(outcome.err().unwrap().code, TrailErrorCode::ApplicationCrashed);
}

#[tokio::test]
async fn an_action_that_kept_sight_of_its_app_returns_at_once() {
    let fixture = Fixture::started().await;

    let value = fixture.guard(None, async { LostSight(false) }).await.unwrap();

    assert!(!value.0);
    assert_eq!(fixture.grace.pending_sleeps(), 0);
}

#[tokio::test]
async fn another_apps_process_ending_does_not_hold_an_action_back() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.send(ended(77, Some("com.example.other"), SystemTime::now()));
        fixture.settle().await;
    };

    fixture.guard(Some(APP), operation).await.unwrap();

    assert_eq!(fixture.grace.pending_sleeps(), 0);
}

#[tokio::test]
async fn an_anr_during_an_action_answers_application_not_responding_with_its_crash_id() {
    let fixture = Fixture::started().await;
    let action = fixture.running(Some(APP)).await;

    fixture.send(anr("ANR", SystemTime::now()));

    let error = action.await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotResponding);
    assert!(detail(&error, "crashId").is_some());
    assert_eq!(detail(&error, "crashKind").as_deref(), Some("anr"));
}

#[tokio::test]
async fn an_anr_raised_before_the_action_is_the_actions_and_after_a_relaunch_it_is_not() {
    let fixture = Fixture::started().await;
    let action = fixture.running(Some(APP)).await;
    fixture.send(anr("ANR-EARLY", SystemTime::now() - Duration::from_secs(2)));
    let error = action.await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotResponding);
    assert_eq!(detail(&error, "crashOccurredBeforeRequest").as_deref(), Some("true"));

    fixture.send(started(43, SystemTime::now() - Duration::from_secs(1)));
    fixture.settle().await;
    let operation = async {
        fixture.send(anr("ANR-OLD", SystemTime::now() - Duration::from_secs(2)));
        fixture.settle().await;
    };
    fixture.guard(Some(APP), operation).await.unwrap();
    // Nor is it left for the next action.
    fixture.guard(Some(APP), async {}).await.unwrap();
}

#[tokio::test]
async fn a_crash_between_commands_fails_the_next_action_once_before_it_runs() {
    let fixture = Fixture::started().await;
    fixture.crash().await;
    let ran = AtomicBool::new(false);
    let operation = || async { ran.store(true, Ordering::SeqCst) };

    let error = fixture.guard(None, operation()).await.unwrap_err();
    assert_crashed(&error, "true");
    assert!(!ran.load(Ordering::SeqCst));

    fixture.guard(None, operation()).await.unwrap();
    assert!(ran.load(Ordering::SeqCst));
}

#[tokio::test]
async fn a_relaunched_app_is_no_longer_answered_with_its_old_crash() {
    let fixture = Fixture::started().await;
    fixture.send(signal(42, APP));
    fixture.send(exit(42, APP));
    fixture.send(started(50, SystemTime::now()));
    fixture.settle().await;
    assert!(!fixture.reports().is_empty());

    fixture.guard(None, async {}).await.unwrap();
}

#[tokio::test]
async fn an_exit_trail_asked_for_is_not_a_crash() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.crash().await;
        Ok(())
    };

    fixture.monitor.expecting_exit(&device(), Some(APP), operation).await.unwrap();

    assert!(fixture.reports().is_empty());
}

#[tokio::test]
async fn reading_a_provisional_crash_can_wait_for_its_report() {
    let fixture = Fixture::started().await;
    fixture.crash().await;
    let id = fixture.reports()[0].id.clone();
    let reference = id[..20].to_lowercase();
    let arrival = async {
        fixture.grace.wait_for_pending_sleeps(1).await;
        fixture.send(live("LATE"));
    };

    let (read, ()) = tokio::join!(fixture.monitor.report(&reference, Some(Duration::from_secs(5))), arrival);

    assert_eq!(read.unwrap().completeness, CrashCompleteness::Complete);
    assert_eq!(fixture.monitor.report(&id, None).await.unwrap().id, id);
}

fn report_of(kind: CrashKind) -> CrashReport {
    CrashReport::new(
        "01J00000000000000000000000",
        device(),
        Some(APP.to_owned()),
        APP_NAME,
        Some(42),
        CrashProcessRole::Application,
        CrashDiscovery::Live,
        kind,
        CrashCompleteness::Provisional,
        UNIX_EPOCH + Duration::from_secs(1_800_000_000),
    )
}

fn frame(index: i64, symbol: &str, file: Option<&str>, line: Option<i64>) -> CrashFrame {
    CrashFrame { index, symbol: Some(symbol.to_owned()), file: file.map(str::to_owned), line, ..Default::default() }
}

#[test]
fn a_js_fatals_top_frame_is_its_js_frame() {
    let mut report = report_of(CrashKind::JsFatal);
    let native = frame(0, "ExceptionsManagerModule.reportException", Some("ExceptionsManagerModule.kt"), Some(52));
    report.crashed_thread = Some(CrashThread::new(None, Some("mqt_native_modules".to_owned()), None, vec![native]));
    let javascript = JavaScriptStackFrame::new(Some("RenderBomb".to_owned()), None, Some(1), Some(1_375_906), false);
    report.javascript_frames = Some(vec![javascript]);

    let error = DaemonCrashMonitor::crashed_error(&report, false);

    assert_eq!(detail(&error, "crashTopFrame").as_deref(), Some("RenderBomb (1:1375906)"));
}

#[test]
fn the_error_names_the_crash_its_headline_and_top_frame() {
    let mut report = report_of(CrashKind::SwiftFatal);
    report.pending_reason = Some(CrashPendingReason::AwaitingSystemReport);
    report.message = Some("CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal".to_owned());
    let frames = vec![
        frame(0, "_assertionFailure", None, None),
        frame(1, "static CrashTrigger.fire(_:)", Some("CrashFixtureView.swift"), Some(76)),
    ];
    report.crashed_thread = Some(CrashThread::new(Some(0), None, None, frames));

    let error = DaemonCrashMonitor::crashed_error(&report, false);

    assert_eq!(error.code, TrailErrorCode::ApplicationCrashed);
    assert_eq!(
        error.message,
        "The application crashed: CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal"
    );
    assert_eq!(
        detail(&error, "crashTopFrame").as_deref(),
        Some("static CrashTrigger.fire(_:) (CrashFixtureView.swift:76)")
    );
    assert_eq!(detail(&error, "crashPendingReason").as_deref(), Some("awaiting_system_report"));
    assert_eq!(detail(&error, "processId").as_deref(), Some("42"));
}

#[tokio::test]
async fn observers_get_the_crash_with_its_system_reports_kept_copy() {
    let fixture = Fixture::started().await;
    let mut updates = fixture.monitor.observe();
    fixture.crash().await;
    fixture.send(live("KEPT"));

    let complete = loop {
        let change = updates.next().await.unwrap();
        if change.report().completeness == CrashCompleteness::Complete {
            break change.report().clone();
        }
    };

    let source = complete.sources.iter().find(|source| source.system_report_id.as_deref() == Some("KEPT")).unwrap();
    assert!(source.file.is_some());
}

#[tokio::test]
async fn a_deleted_crash_is_not_written_back_by_its_deadline_nor_by_its_late_report() {
    let fixture = Fixture::with(Vec::new(), Lookup::default(), Some(Duration::from_millis(200))).await;
    fixture.crash().await;
    assert_eq!(fixture.reports().len(), 1);
    let id = fixture.reports()[0].id.clone();

    fixture.monitor.delete(&[id]).unwrap();
    fixture.send(live("LATE"));
    fixture.settle().await;
    fixture.offset.advance(5);
    fixture.monitor.tick(&device());

    assert!(fixture.reports().is_empty());
    assert!(fixture.store.known_system_report_ids(&device()).contains("LATE"));
}

#[tokio::test]
async fn an_exit_with_no_crash_evidence_is_never_a_crash_and_never_fails_an_action() {
    let fixture = Fixture::with(Vec::new(), Lookup::default(), Some(Duration::from_millis(200))).await;
    fixture.send(exit(42, APP));
    fixture.settle().await;

    fixture.offset.advance(5);
    fixture.monitor.tick(&device());

    assert!(fixture.reports().is_empty());
    fixture.guard(None, async {}).await.unwrap();
}

#[tokio::test]
async fn a_crash_of_another_app_does_not_fail_an_action_about_the_selected_app() {
    let fixture = Fixture::started().await;
    let other = "com.example.other";
    fixture.send(signal(77, other));
    fixture.send(exit(77, other));
    fixture.settle().await;
    assert!(!fixture.reports().is_empty());

    fixture.guard(Some(APP), async {}).await.unwrap();
    // An action that names the other app meets its crash.
    assert!(fixture.guard(Some(other), async {}).await.is_err());
}

#[tokio::test]
async fn a_crash_nobody_heard_about_stops_failing_actions_after_5_minutes() {
    let fixture = Fixture::started().await;
    fixture.crash().await;
    assert!(!fixture.reports().is_empty());

    fixture.offset.advance(DaemonCrashMonitor::NOTICE_LIFETIME.as_secs() + 1);

    fixture.guard(None, async {}).await.unwrap();
}

#[tokio::test]
async fn a_preinstalled_apps_crash_is_the_systems_and_never_what_an_action_meets() {
    let gms = "com.google.android.gms";
    let installed = InstalledApplication::new(gms, "Google Play services", true, None, None, None).unwrap();
    let fixture = Fixture::with(Vec::new(), Lookup::answering(installed), None).await;
    fixture.lookup.wait_for(1).await;
    fixture.send(signal(90, gms));
    fixture.send(exit(90, gms));
    fixture.settle().await;

    let all = DaemonCrashFilter { include_system: true, ..Default::default() };
    assert_eq!(fixture.store.reports(&all)[0].process_role, CrashProcessRole::System);
    assert!(fixture.reports().is_empty());
    fixture.guard(None, async {}).await.unwrap();
}

#[tokio::test]
async fn losing_sight_of_an_app_that_was_already_down_answers_at_once() {
    let fixture = Fixture::started().await;
    fixture.send(ended(42, Some(APP), SystemTime::now() - Duration::from_secs(1)));
    fixture.settle().await;

    let value = fixture.guard(Some(APP), async { LostSight(true) }).await.unwrap();

    assert!(value.0);
    assert_eq!(fixture.grace.pending_sleeps(), 0);
}

#[tokio::test]
async fn bringing_a_crashed_app_back_is_not_refused_with_its_crash() {
    let fixture = Fixture::started().await;
    fixture.crash().await;
    assert!(!fixture.reports().is_empty());

    fixture.monitor.guard_action(&device(), Some(APP), true, async { Ok(()) }).await.unwrap();

    fixture.guard(Some(APP), async {}).await.unwrap();
}

#[tokio::test]
async fn the_report_of_an_exit_trail_asked_for_never_comes_back_from_history() {
    let fixture = Fixture::started().await;
    let operation = async {
        fixture.send(exit(42, APP));
        fixture.settle().await;
        Ok(())
    };
    fixture.monitor.expecting_exit(&device(), Some(APP), operation).await.unwrap();

    fixture.send(live("ASKED"));
    fixture.settle().await;

    assert!(fixture.store.forgotten_system_report_ids(&device()).contains("ASKED"));
    assert!(fixture.reports().is_empty());
}
