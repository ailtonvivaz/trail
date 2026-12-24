//! The crash watch of a platform whose evidence lives behind a Session generation: it follows the
//! generations and never opens a Session.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::mpsc;
use trail_application::InstalledApplication;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, RuntimeClock, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_daemon_services::{DaemonCrashMonitor, DaemonCrashStore};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_diagnostics::{
    CrashAssemblerConfiguration, CrashEvidence, CrashEvidenceProvider, CrashEvidenceSubscription, CrashSystemReport,
    CrashWatchTarget,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use trail_session::{
    PassiveSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionHandle,
};

#[derive(Debug, Clone, PartialEq, Eq)]
enum Moment {
    Watched(String),
    Refused(String),
    History(String),
    Applications(String),
    Closed,
}

struct SessionBoundProvider {
    moments: mpsc::UnboundedSender<Moment>,
    applications: Vec<InstalledApplication>,
    live: Mutex<Option<EventSender<TrailResult<CrashEvidence>>>>,
    /// How many of the next watches do not open.
    refusals: AtomicUsize,
}

fn stream_error() -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "The stream is not available.")
}

impl SessionBoundProvider {
    /// The platform's stream breaks under the open watch.
    fn break_watch(&self) {
        let source = self.live.lock().unwrap().take().expect("a watch is open");
        source.send(Err(stream_error()));
    }
}

fn session_of(target: &CrashWatchTarget<PassiveSessionAccess>) -> String {
    target.session.as_ref().map_or_else(|| "none".to_owned(), |session| session.session_id().to_owned())
}

#[async_trait]
impl CrashEvidenceProvider<PassiveSessionAccess> for SessionBoundProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    fn requires_session(&self) -> bool {
        true
    }

    async fn installed_applications(
        &self,
        target: &CrashWatchTarget<PassiveSessionAccess>,
    ) -> TrailResult<Vec<InstalledApplication>> {
        let _ = self.moments.send(Moment::Applications(session_of(target)));
        Ok(self.applications.clone())
    }

    async fn watch(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<CrashEvidenceSubscription> {
        if self.refusals.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |left| left.checked_sub(1)).is_ok() {
            let _ = self.moments.send(Moment::Refused(session_of(target)));
            return Err(stream_error());
        }
        let _ = self.moments.send(Moment::Watched(session_of(target)));
        let (source, events) = event_stream::<TrailResult<CrashEvidence>>(Buffering::Unbounded);
        *self.live.lock().unwrap() = Some(source.clone());
        let moments = self.moments.clone();
        Ok(CrashEvidenceSubscription::new(events, move || {
            let (source, moments) = (source.clone(), moments.clone());
            async move {
                source.finish();
                let _ = moments.send(Moment::Closed);
            }
        }))
    }

    async fn history(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Vec<CrashSystemReport>> {
        let _ = self.moments.send(Moment::History(session_of(target)));
        Ok(Vec::new())
    }
}

struct Rig {
    device_id: DeviceId,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    provider: Arc<SessionBoundProvider>,
    runtime: Arc<RuntimeCoordinator>,
    monitor: DaemonCrashMonitor,
    moments: mpsc::UnboundedReceiver<Moment>,
    lookups: Arc<AtomicUsize>,
    _directory: TempDir,
}

impl Rig {
    fn new(applications: Vec<InstalledApplication>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "passive-monitor").unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id.clone(),
            "Device passive-monitor",
            "Fake",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some("boot-passive-monitor".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(init).unwrap()]));
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-passive-monitor", vec![adapter.clone()]);
        configuration.policy = RuntimePolicy { idle_retention_nanoseconds: 10, ..RuntimePolicy::DEFAULT };
        configuration.clock = clock.clone();
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        let (sender, moments) = mpsc::unbounded_channel();
        let provider = Arc::new(SessionBoundProvider {
            moments: sender,
            applications,
            live: Mutex::default(),
            refusals: AtomicUsize::new(0),
        });
        let lookups = Arc::new(AtomicUsize::new(0));
        let directory = TempDir::new().unwrap();
        let (counted, generations) = (lookups.clone(), runtime.clone());
        let monitor = DaemonCrashMonitor::with(
            DaemonCrashStore::new(directory.path()),
            vec![provider.clone()],
            // The daemon's own lookup opens a Session: for a Session-bound platform it never runs.
            Arc::new(move |_| {
                counted.fetch_add(1, Ordering::SeqCst);
                Box::pin(async { Vec::new() })
            }),
            CrashAssemblerConfiguration::default(),
            SystemTime::now,
            clock.clone(),
            Some(Arc::new(move |device_id| generations.session_generations(&device_id))),
        );
        Self { device_id, adapter, clock, provider, runtime, monitor, moments, lookups, _directory: directory }
    }

    async fn open(&self, suffix: &str) -> SessionHandle {
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            format!("monitor-{suffix}"),
            "monitor.test",
            format!("correlation-{suffix}"),
            None,
        )
        .unwrap();
        self.runtime.open_session(&self.device_id, &owner).await.unwrap()
    }

    async fn next(&mut self) -> Moment {
        self.moments.recv().await.expect("the provider is alive")
    }

    /// The watch of a new generation: the apps, the watch and then the history.
    async fn expect_opening(&mut self, session_id: &str) {
        assert_eq!(self.next().await, Moment::Applications(session_id.to_owned()));
        self.expect_watch(session_id).await;
    }

    async fn advance_to_reopen(&self, seconds: u64) {
        self.clock.advance_to_sleep_until(self.clock.now() + seconds * 1_000_000_000).await;
    }

    async fn expect_watch(&mut self, session_id: &str) {
        assert_eq!(self.next().await, Moment::Watched(session_id.to_owned()));
        assert_eq!(self.next().await, Moment::History(session_id.to_owned()));
    }

    fn retire(&self) {
        self.clock.advance_by(10);
        self.runtime.retire_idle_sessions();
    }

    async fn finish(self) {
        self.monitor.shutdown();
        self.runtime.shutdown().await;
    }
}

#[tokio::test]
async fn watching_creates_no_session_and_the_watch_opens_on_ready_through_the_passive_access() {
    let application = InstalledApplication::new("com.example.app", "Example", false, None, None, None).unwrap();
    let mut rig = Rig::new(vec![application]);

    rig.monitor.watch(&rig.device_id);
    assert_eq!(rig.adapter.create_count(), 0);

    let handle = rig.open("ready").await;
    let session_id = handle.access().session_id().to_owned();
    rig.expect_opening(&session_id).await;
    assert_eq!(rig.lookups.load(Ordering::SeqCst), 0);
    assert_eq!(rig.adapter.create_count(), 1);

    handle.close();
    rig.finish().await;
}

#[tokio::test]
async fn an_idle_session_retires_with_the_monitor_on_and_the_watch_closes() {
    let mut rig = Rig::new(Vec::new());
    rig.monitor.watch(&rig.device_id);

    let handle = rig.open("idle").await;
    let session_id = handle.access().session_id().to_owned();
    rig.expect_opening(&session_id).await;

    handle.close();
    rig.retire();

    assert_eq!(rig.next().await, Moment::Closed);
    assert_eq!(rig.adapter.create_count(), 1);
    assert_eq!(rig.lookups.load(Ordering::SeqCst), 0);
    rig.finish().await;
}

#[tokio::test]
async fn a_new_generation_reopens_the_watch_and_reads_the_history_again() {
    let mut rig = Rig::new(Vec::new());
    rig.monitor.watch(&rig.device_id);

    let first = rig.open("first").await;
    let first_id = first.access().session_id().to_owned();
    rig.expect_opening(&first_id).await;
    first.close();
    rig.retire();
    assert_eq!(rig.next().await, Moment::Closed);

    let second = rig.open("second").await;
    let second_id = second.access().session_id().to_owned();
    assert_ne!(second_id, first_id);
    rig.expect_opening(&second_id).await;
    assert_eq!(rig.lookups.load(Ordering::SeqCst), 0);

    second.close();
    rig.finish().await;
}

#[tokio::test]
async fn a_watch_that_breaks_is_opened_again_on_the_same_generation_until_it_holds() {
    let mut rig = Rig::new(Vec::new());
    rig.monitor.watch(&rig.device_id);
    let handle = rig.open("broken").await;
    let session_id = handle.access().session_id().to_owned();
    rig.expect_opening(&session_id).await;

    rig.provider.refusals.store(1, Ordering::SeqCst);
    rig.provider.break_watch();
    assert_eq!(rig.next().await, Moment::Closed);
    rig.advance_to_reopen(1).await;
    assert_eq!(rig.next().await, Moment::Refused(session_id.clone()));
    rig.advance_to_reopen(2).await;
    rig.expect_watch(&session_id).await;

    // It held for a while: the next break waits the shortest time again.
    rig.clock.advance_by(30_000_000_000);
    rig.provider.break_watch();
    assert_eq!(rig.next().await, Moment::Closed);
    rig.advance_to_reopen(1).await;
    rig.expect_watch(&session_id).await;
    assert_eq!(rig.adapter.create_count(), 1);
    assert_eq!(rig.lookups.load(Ordering::SeqCst), 0);

    handle.close();
    rig.finish().await;
}

#[tokio::test]
async fn unwatching_ends_the_subscription_to_the_generations_and_closes_the_open_watch() {
    let mut rig = Rig::new(Vec::new());
    rig.monitor.watch(&rig.device_id);
    let handle = rig.open("unwatch").await;
    let session_id = handle.access().session_id().to_owned();
    rig.expect_opening(&session_id).await;

    rig.monitor.unwatch(&rig.device_id);
    assert_eq!(rig.next().await, Moment::Closed);
    handle.close();
    rig.finish().await;
}
