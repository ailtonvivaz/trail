//! The daemon's Camera lifecycle: which Session each intent holds, what every operation publishes,
//! and what ends a lease.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::Notify;
use tokio::task::JoinHandle;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_daemon_application::{CameraBackend, CameraLeaseOwnership, DaemonCameraController};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState, SafeDiagnostic,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::DeviceSessionAccess;
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use trail_tools::{
    CameraActivationConfirmationResult, CameraMutationOperation, CameraMutationResult, CameraRuntimeHealthResult,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection,
    CameraTransactionDisposition, CameraTransactionReport,
};

/// Holds one call of the probe until the test lets it go.
#[derive(Default)]
struct Gate {
    armed: Mutex<bool>,
    started: Notify,
    resumed: Notify,
}

impl Gate {
    fn arm(&self) {
        *lock(&self.armed) = true;
    }

    async fn pass(&self) {
        if !std::mem::take(&mut *lock(&self.armed)) {
            return;
        }
        self.started.notify_one();
        self.resumed.notified().await;
    }

    async fn started(&self) {
        self.started.notified().await;
    }

    fn resume(&self) {
        self.resumed.notify_one();
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct Calls {
    set: usize,
    clear: usize,
    cleanup: usize,
    restart: usize,
    health: usize,
}

struct ProbeState {
    runtime: CameraRuntimeSnapshot,
    calls: Calls,
    next_clear_failure: Option<TrailError>,
    next_clear_waits_for_restart: bool,
    next_set_is_pending: bool,
    next_active_release: Option<CameraTransactionDisposition>,
    subscribers: Vec<(DeviceSessionAccess, EventSender<CameraRuntimeHealthResult>)>,
}

/// A Camera provider that keeps one runtime in memory.
struct Probe {
    state: Mutex<ProbeState>,
    producer_events: bool,
    set_gate: Gate,
    release_gate: Gate,
    health_gate: Gate,
    health_after_read_gate: Gate,
}

fn snapshot(
    state: CameraRuntimeState,
    active: Option<CameraSource>,
    pending: Option<CameraSource>,
    application_id: Option<String>,
) -> CameraRuntimeSnapshot {
    let mut snapshot = CameraRuntimeSnapshot::new(state);
    snapshot.active_source = active;
    snapshot.pending_source = pending;
    snapshot.application_id = application_id;
    snapshot
}

fn mutation(
    operation: CameraMutationOperation,
    previous: CameraRuntimeSnapshot,
    current: CameraRuntimeSnapshot,
    access: &DeviceSessionAccess,
) -> CameraMutationResult {
    CameraMutationResult {
        device_id: access.device_id().clone(),
        session_id: access.session_id().to_owned(),
        generation: access.generation(),
        report: CameraTransactionReport {
            operation,
            disposition: CameraTransactionDisposition::Committed,
            previous,
            current,
            failure: None,
            rollback_failure: None,
        },
    }
}

impl Probe {
    fn new(producer_events: bool) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(ProbeState {
                runtime: CameraRuntimeSnapshot::new(CameraRuntimeState::Off),
                calls: Calls::default(),
                next_clear_failure: None,
                next_clear_waits_for_restart: false,
                next_set_is_pending: false,
                next_active_release: None,
                subscribers: Vec::new(),
            }),
            producer_events,
            set_gate: Gate::default(),
            release_gate: Gate::default(),
            health_gate: Gate::default(),
            health_after_read_gate: Gate::default(),
        })
    }

    fn state(&self) -> MutexGuard<'_, ProbeState> {
        lock(&self.state)
    }

    fn runtime(&self) -> CameraRuntimeSnapshot {
        self.state().runtime.clone()
    }

    /// A source the provider already holds without the controller having started it.
    fn seed(&self, restored: CameraRuntimeSnapshot) {
        self.state().runtime = restored;
    }

    /// The producer stops on its own (a Mac camera unplugged): only a read sees it.
    fn fail_producer(&self) {
        let mut state = self.state();
        let previous = state.runtime.clone();
        state.runtime = snapshot(CameraRuntimeState::Failed, previous.active_source, None, previous.application_id);
    }

    /// The producer stops on its own and the provider says so, with no read.
    fn fail_producer_and_signal(&self) {
        self.fail_producer();
        let state = self.state();
        for (access, sender) in &state.subscribers {
            sender.send(CameraRuntimeHealthResult {
                device_id: access.device_id().clone(),
                session_id: access.session_id().to_owned(),
                generation: access.generation(),
                healthy: false,
                runtime: state.runtime.clone(),
            });
        }
    }

    fn subscriber_count(&self) -> usize {
        self.state().subscribers.iter().filter(|(_, sender)| !sender.is_terminated()).count()
    }

    fn do_clear(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        let mut state = self.state();
        state.calls.clear += 1;
        if let Some(failure) = state.next_clear_failure.take() {
            return Err(failure);
        }
        let previous = state.runtime.clone();
        if state.next_clear_waits_for_restart && previous.active_source.is_some() {
            state.next_clear_waits_for_restart = false;
            // Android: the boot keeps the source until the approved restart.
            let mut kept = snapshot(
                CameraRuntimeState::Active,
                previous.active_source.clone(),
                None,
                previous.application_id.clone(),
            );
            kept.diagnostic = Some(SafeDiagnostic::new(
                "android_camera_clear_requires_cold_boot",
                "The Android Camera stays on this source until the device restarts.",
                Vec::new(),
            ));
            state.runtime = kept;
        } else {
            state.runtime = CameraRuntimeSnapshot::new(CameraRuntimeState::Off);
        }
        Ok(mutation(CameraMutationOperation::Clear, previous, state.runtime.clone(), access))
    }
}

#[async_trait]
impl CameraBackend for Probe {
    async fn set_source(
        &self,
        selection: &CameraSourceSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        self.state().calls.set += 1;
        self.set_gate.pass().await;
        let mut state = self.state();
        let previous = state.runtime.clone();
        let source = Some(selection.source.clone());
        let application = Some(selection.application_id.clone());
        state.runtime = if std::mem::take(&mut state.next_set_is_pending) {
            snapshot(CameraRuntimeState::Pending, None, source, application)
        } else {
            snapshot(CameraRuntimeState::Active, source, None, application)
        };
        Ok(mutation(CameraMutationOperation::SetSource, previous, state.runtime.clone(), access))
    }

    async fn clear(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.do_clear(access)
    }

    /// Clears like the person's clear (counted in both) but keeps their choice.
    async fn cleanup(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.state().calls.cleanup += 1;
        self.do_clear(access)
    }

    async fn health(&self, access: &DeviceSessionAccess) -> TrailResult<CameraRuntimeHealthResult> {
        self.state().calls.health += 1;
        self.health_gate.pass().await;
        let runtime = self.runtime();
        let result = CameraRuntimeHealthResult {
            device_id: access.device_id().clone(),
            session_id: access.session_id().to_owned(),
            generation: access.generation(),
            healthy: runtime.state != CameraRuntimeState::Failed,
            runtime,
        };
        self.health_after_read_gate.pass().await;
        Ok(result)
    }

    async fn restart_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        let mut state = self.state();
        state.calls.restart += 1;
        let previous = state.runtime.clone();
        let source = previous.pending_source.clone().or_else(|| previous.active_source.clone());
        let next = if source.is_none() { CameraRuntimeState::Off } else { CameraRuntimeState::Active };
        state.runtime = snapshot(next, source, None, None);
        Ok(mutation(CameraMutationOperation::RestartRuntime, previous, state.runtime.clone(), access))
    }

    async fn release_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.release_gate.pass().await;
        let mut state = self.state();
        let previous = state.runtime.clone();
        if let Some(disposition) = state.next_active_release.take() {
            let mut result = mutation(CameraMutationOperation::ReleaseRuntime, previous, state.runtime.clone(), access);
            result.report.disposition = disposition;
            return Ok(result);
        }
        let source = previous.active_source.clone().or_else(|| previous.pending_source.clone());
        let next = if source.is_none() { CameraRuntimeState::Off } else { CameraRuntimeState::Pending };
        state.runtime = snapshot(next, None, source, None);
        Ok(mutation(CameraMutationOperation::ReleaseRuntime, previous, state.runtime.clone(), access))
    }

    async fn confirm_active(&self, access: &DeviceSessionAccess) -> TrailResult<CameraActivationConfirmationResult> {
        let mut state = self.state();
        let previous = state.runtime.clone();
        if previous.state == CameraRuntimeState::Pending && previous.pending_source.is_some() {
            state.runtime =
                snapshot(CameraRuntimeState::Active, previous.pending_source, None, previous.application_id);
        }
        Ok(CameraActivationConfirmationResult {
            device_id: access.device_id().clone(),
            session_id: access.session_id().to_owned(),
            generation: access.generation(),
            confirmed: state.runtime.state == CameraRuntimeState::Active,
            runtime: state.runtime.clone(),
        })
    }

    async fn health_changes(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<CameraRuntimeHealthResult>> {
        if !self.producer_events {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No producer events."));
        }
        let (sender, stream) = event_stream(Buffering::Unbounded);
        self.state().subscribers.push((access.clone(), sender));
        Ok(stream)
    }
}

struct Fixture {
    device_id: DeviceId,
    runtime: Arc<DaemonRuntimeService>,
    backend: Arc<Probe>,
    controller: Arc<DaemonCameraController>,
}

fn descriptor(device_id: &DeviceId, state: DeviceObservedState, boot: Option<&str>) -> DeviceDescriptor {
    let mut device = DeviceDescriptorInit::new(
        device_id.clone(),
        "Camera device",
        device_id.namespace().platform().as_str(),
        state,
        1,
    );
    device.boot_identity = boot.map(str::to_owned);
    DeviceDescriptor::new(device).unwrap()
}

impl Fixture {
    fn new(suffix: &str) -> Self {
        Self::with_producer_events(suffix, true)
    }

    fn with_producer_events(suffix: &str, producer_events: bool) -> Self {
        Self::for_device(suffix, DeviceNamespace::IosSimulator, producer_events)
    }

    fn for_device(suffix: &str, namespace: DeviceNamespace, producer_events: bool) -> Self {
        let device_id = DeviceId::new(namespace, format!("camera-controller-{suffix}")).unwrap();
        let boot = format!("camera-boot-{suffix}");
        let device = descriptor(&device_id, DeviceObservedState::Started, Some(&boot));
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures("camera", namespace, vec![device], None, None, None));
        let mut configuration =
            DaemonRuntimeServiceConfiguration::new(format!("daemon-camera-{suffix}"), vec![adapter]);
        configuration.clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let backend = Probe::new(producer_events);
        let controller = DaemonCameraController::new(runtime.clone(), backend.clone());
        Self { device_id, runtime, backend, controller }
    }

    fn expect_lease_count(&self, count: usize) {
        let session = self.runtime.session_snapshots().into_iter().next().expect("a Session");
        assert_eq!(session.refcount, count);
        assert_eq!(session.owners.len(), count);
    }

    async fn set(&self, source: &CameraSource, suffix: &str) -> TrailResult<CameraMutationResult> {
        let selection = selection(source.clone(), suffix);
        self.controller.set_source(&self.device_id, selection, owner(suffix), None).await
    }

    fn spawn_set(&self, source: &CameraSource, suffix: &str) -> JoinHandle<TrailResult<CameraMutationResult>> {
        let (controller, device_id) = (self.controller.clone(), self.device_id.clone());
        let (selection, owner) = (selection(source.clone(), suffix), owner(suffix));
        tokio::spawn(async move { controller.set_source(&device_id, selection, owner, None).await })
    }

    fn ownership(&self) -> Option<CameraLeaseOwnership> {
        self.controller.ownership(&self.device_id)
    }

    fn retained(&self) -> bool {
        self.controller.has_retained_lease(&self.device_id)
    }

    fn published(&self) -> (CameraRuntimeState, bool) {
        let latest = self.controller.states().latest(&self.device_id).expect("a published state");
        (latest.runtime.state, latest.healthy)
    }

    fn published_code(&self) -> Option<String> {
        self.controller.states().latest(&self.device_id)?.runtime.diagnostic.map(|diagnostic| diagnostic.code)
    }

    fn observe_catalog(&self, state: DeviceObservedState, boot: Option<&str>) {
        let device = descriptor(&self.device_id, state, boot);
        self.controller.devices_observed(&DeviceDiscoverySnapshot::new(vec![device], Vec::new()));
    }

    async fn finish(self) {
        self.controller.shutdown().await;
        self.runtime.shutdown().await;
    }
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(
        SessionClientKind::Test,
        "camera-controller-tests",
        "tools.camera.lifecycle",
        format!("camera-{suffix}"),
        None,
    )
    .unwrap()
}

fn selection(source: CameraSource, suffix: &str) -> CameraSourceSelection {
    CameraSourceSelection::new(source, format!("com.example.{suffix}")).unwrap()
}

fn file(kind: CameraSourceKind, path: &str) -> CameraSource {
    CameraSource::new(kind, Some(path.to_owned()), None, CameraSourceFit::Contain, None).unwrap()
}

fn video(path: &str) -> CameraSource {
    file(CameraSourceKind::Video, path)
}

fn webcam(id: &str) -> CameraSource {
    CameraSource::new(CameraSourceKind::Webcam, None, Some(id.to_owned()), CameraSourceFit::Contain, None).unwrap()
}

/// Lets the other tasks run until `condition` holds: work the controller does off its caller.
async fn wait_until(condition: impl Fn() -> bool) {
    for _ in 0..10_000 {
        if condition() {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("the condition was not reached");
}

async fn let_others_run() {
    for _ in 0..200 {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn a_video_swap_reuses_one_lease_release_detaches_and_restart_reacquires() {
    let fixture = Fixture::new("retained");
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());

    fixture.set(&video("/tmp/first.mov"), "first").await.unwrap();
    let first = fixture.ownership().unwrap();
    assert!(fixture.retained());
    fixture.expect_lease_count(1);

    let health = controller.runtime_health(&device, owner("health"), Some(&first)).await.unwrap();
    let confirmation = controller.confirm_active(&device, owner("confirm"), Some(&first)).await.unwrap();
    assert!(health.healthy);
    assert!(confirmation.confirmed);
    fixture.expect_lease_count(1);

    let second = selection(webcam("camera-1"), "second");
    controller.set_source(&device, second, owner("swap"), Some(&first)).await.unwrap();
    fixture.expect_lease_count(1);

    let released = controller.release_runtime(&device, owner("release"), Some(&first)).await.unwrap();
    assert_eq!(released.report.current.state, CameraRuntimeState::Pending);
    assert!(!fixture.retained());
    fixture.expect_lease_count(0);

    let detached = fixture.ownership().unwrap();
    controller.restart_runtime(&device, owner("restart"), Some(&detached)).await.unwrap();
    assert!(fixture.retained());
    fixture.expect_lease_count(1);

    controller.clear(&device, owner("clear"), Some(&detached)).await.unwrap();
    assert_eq!(fixture.ownership(), None);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn camera_release_detaches_an_unchanged_android_emulator_scene() {
    for scene in [video("/tmp/scene.mp4"), webcam("webcam0")] {
        let fixture = Fixture::for_device("emulator", DeviceNamespace::AndroidEmulator, false);
        let active = fixture.set(&scene, "scene").await.unwrap().report.current;
        fixture.expect_lease_count(0);
        fixture.backend.state().next_active_release = Some(CameraTransactionDisposition::Unchanged);

        let result = fixture.controller.release_runtime(&fixture.device_id, owner("release"), None).await.unwrap();

        assert_eq!(result.report.current, active);
        assert_eq!(result.report.current.active_source, Some(scene));
        assert_eq!(result.report.disposition, CameraTransactionDisposition::Unchanged);
        assert_eq!(fixture.published(), (CameraRuntimeState::Active, true));
        assert!(fixture.ownership().is_some());
        assert!(!fixture.retained());
        fixture.expect_lease_count(0);

        fixture.controller.clear(&fixture.device_id, owner("clear"), None).await.unwrap();
        assert_eq!(fixture.ownership(), None);
        fixture.expect_lease_count(0);
        fixture.finish().await;
    }
}

#[tokio::test]
async fn camera_release_rejects_a_host_producer_that_is_still_active() {
    let fixture = Fixture::new("producer");
    fixture.set(&video("/tmp/scene.mov"), "scene").await.unwrap();
    let ownership = fixture.ownership();
    fixture.backend.state().next_active_release = Some(CameraTransactionDisposition::Unchanged);

    let error = fixture.controller.release_runtime(&fixture.device_id, owner("release"), None).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Internal);
    assert_eq!(fixture.ownership(), ownership);
    assert!(fixture.retained());
    fixture.expect_lease_count(1);
    fixture.finish().await;
}

#[tokio::test]
async fn camera_release_rejects_a_committed_active_emulator_scene() {
    let fixture = Fixture::for_device("emulator", DeviceNamespace::AndroidEmulator, false);
    fixture.set(&webcam("webcam0"), "scene").await.unwrap();
    fixture.backend.state().next_active_release = Some(CameraTransactionDisposition::Committed);
    let ownership = fixture.ownership().unwrap();

    let error = fixture.controller.release_runtime(&fixture.device_id, owner("release"), None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Internal);
    assert_eq!(fixture.ownership(), Some(ownership));
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn camera_lease_ends_when_the_android_video_becomes_active() {
    let fixture = Fixture::for_device("emulator-video", DeviceNamespace::AndroidEmulator, false);
    let source = video("/tmp/clip.mp4");
    fixture.backend.state().next_set_is_pending = true;
    fixture.set(&source, "emulator-video").await.unwrap();
    fixture.expect_lease_count(1);

    let controller = &fixture.controller;
    let device = &fixture.device_id;
    let confirmed = controller.confirm_active(device, owner("confirm"), None).await.unwrap();
    assert_eq!(confirmed.runtime.active_source, Some(source.clone()));
    fixture.expect_lease_count(0);
    let restarted = controller.restart_runtime(device, owner("restart"), None).await.unwrap();
    assert_eq!(restarted.report.current.active_source, Some(source));
    fixture.expect_lease_count(0);
    controller.clear(device, owner("clear"), None).await.unwrap();
    assert_eq!(fixture.ownership(), None);
    fixture.finish().await;
}

#[tokio::test]
async fn camera_lease_is_unnecessary_for_a_restored_android_video() {
    let fixture = Fixture::for_device("emulator-restored", DeviceNamespace::AndroidEmulator, false);
    let scene = snapshot(CameraRuntimeState::Active, Some(video("/tmp/clip.mp4")), None, None);
    fixture.backend.seed(scene.clone());
    let state = fixture.controller.observed_state(&fixture.device_id, owner("read")).await.unwrap();
    assert_eq!(state.runtime, scene);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn an_active_still_image_keeps_its_intent_without_a_session_lease() {
    let fixture = Fixture::new("image");
    let image = file(CameraSourceKind::Image, "/tmp/source.png");
    fixture.backend.state().next_set_is_pending = true;

    fixture.set(&image, "image").await.unwrap();
    assert!(fixture.retained());
    fixture.expect_lease_count(1);

    let confirmed = fixture.controller.confirm_active(&fixture.device_id, owner("image-confirm"), None).await.unwrap();
    assert!(confirmed.confirmed);
    assert_eq!(confirmed.runtime.active_source, Some(image));
    assert!(fixture.ownership().is_some());
    assert!(!fixture.retained());
    fixture.expect_lease_count(0);

    fixture.controller.clear(&fixture.device_id, owner("image-clear"), None).await.unwrap();
    assert_eq!(fixture.backend.state().calls.clear, 1);
    // The person's own clear forgets the choice: it is not a cleanup.
    assert_eq!(fixture.backend.state().calls.cleanup, 0);
    assert_eq!(fixture.ownership(), None);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn a_stale_ownership_cannot_mutate_a_newer_generation() {
    let fixture = Fixture::new("stale");
    fixture.set(&video("/tmp/stale.mov"), "stale").await.unwrap();
    let mut stale = fixture.ownership().unwrap();
    stale.generation += 1;

    let error =
        fixture.controller.restart_runtime(&fixture.device_id, owner("stale-restart"), Some(&stale)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    assert_eq!(fixture.backend.state().calls.restart, 0);
    fixture.expect_lease_count(1);
    fixture.finish().await;
}

#[tokio::test]
async fn a_cold_boot_clear_failure_keeps_the_source_and_its_lease() {
    let fixture = Fixture::new("clear-cold-boot");
    let source = webcam("webcam1");
    fixture.set(&source, "clear-cold-boot").await.unwrap();
    let ownership = fixture.ownership().unwrap();
    let expected =
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "Clearing this Camera source requires a cold boot.")
            .detail("operation", "clear")
            .detail("reason", "cold_boot_required")
            .detail("requiredFlag", "-camera-back imagefile:/trail/source.png");
    fixture.backend.state().next_clear_failure = Some(expected.clone());

    let error = fixture.controller.clear(&fixture.device_id, owner("fail"), Some(&ownership)).await.unwrap_err();
    assert_eq!(error, expected);
    assert_eq!(fixture.ownership(), Some(ownership.clone()));
    assert!(fixture.retained());
    assert_eq!(fixture.backend.runtime().active_source, Some(source));
    fixture.expect_lease_count(1);

    fixture.controller.clear(&fixture.device_id, owner("again"), Some(&ownership)).await.unwrap();
    assert_eq!(fixture.ownership(), None);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn a_clear_that_waits_for_the_device_restart_is_accepted() {
    let fixture = Fixture::new("clear-restart");
    fixture.set(&webcam("webcam1"), "clear-restart").await.unwrap();
    let ownership = fixture.ownership().unwrap();
    fixture.backend.state().next_clear_waits_for_restart = true;

    let result = fixture.controller.clear(&fixture.device_id, owner("clear"), Some(&ownership)).await.unwrap();
    let diagnostic = result.report.current.diagnostic.unwrap();
    assert_eq!(diagnostic.code, "android_camera_clear_requires_cold_boot");
    assert_eq!(fixture.ownership(), None);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn cancel_and_repeated_shutdown_converge_on_one_cleanup_and_no_leaked_lease() {
    let fixture = Fixture::new("cancel");
    let source = video("/tmp/cancel.mov");
    fixture.backend.set_gate.arm();
    let set = fixture.spawn_set(&source, "cancel");
    fixture.backend.set_gate.started().await;
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());
    let cancel = tokio::spawn(async move { controller.cancel(&device, None).await });
    wait_until(|| fixture.controller.is_termination_pending(&fixture.device_id)).await;
    fixture.backend.set_gate.resume();

    cancel.await.unwrap().unwrap();
    assert_eq!(set.await.unwrap().unwrap_err().code, TrailErrorCode::Cancelled);
    assert_eq!(fixture.backend.state().calls.clear, 1);
    fixture.expect_lease_count(0);

    fixture.set(&source, "cancel").await.unwrap();
    tokio::join!(fixture.controller.shutdown(), fixture.controller.shutdown());
    assert_eq!(fixture.backend.state().calls.clear, 2);
    // Cancel and shutdown are cleanups nobody asked for: the person's choice is kept.
    assert_eq!(fixture.backend.state().calls.cleanup, 2);
    fixture.expect_lease_count(0);

    let refused = fixture.set(&source, "cancel").await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn every_lifecycle_operation_publishes_the_state_it_leaves() {
    let fixture = Fixture::new("publish");
    let mut changes = fixture.controller.states().changes(&fixture.device_id);
    assert!(fixture.controller.states().latest(&fixture.device_id).is_none());

    let source = video("/tmp/publish.mov");
    fixture.set(&source, "publish").await.unwrap();
    assert_eq!(fixture.published(), (CameraRuntimeState::Active, true));
    let first = changes.next().await.unwrap();
    assert_eq!(first.runtime.state, CameraRuntimeState::Active);
    assert_eq!(first.runtime.active_source, Some(source));

    fixture.controller.clear(&fixture.device_id, owner("publish-clear"), None).await.unwrap();
    assert_eq!(fixture.published().0, CameraRuntimeState::Off);
    assert_eq!(changes.next().await.unwrap().runtime.state, CameraRuntimeState::Off);
    assert_eq!(fixture.backend.state().calls.health, 0);
    fixture.finish().await;
}

#[tokio::test]
async fn every_new_observer_reads_the_device_and_never_makes_a_mutation_conflict() {
    let fixture = Fixture::new("observer");
    fixture.backend.health_gate.arm();
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());
    let observed = tokio::spawn(async move { controller.observed_state(&device, owner("read")).await });
    fixture.backend.health_gate.started().await;

    // A mutation that arrives during the observer's read waits for it instead of claimConflict.
    let source = video("/tmp/observer.mov");
    let set = fixture.spawn_set(&source, "observer");
    let_others_run().await;
    fixture.backend.health_gate.resume();

    assert_eq!(observed.await.unwrap().unwrap().runtime.state, CameraRuntimeState::Off);
    assert_eq!(set.await.unwrap().unwrap().report.current.state, CameraRuntimeState::Active);
    assert_eq!(fixture.published().0, CameraRuntimeState::Active);

    // The producer dies on its own: the held state still says healthy. A new observer reads the
    // device again instead of trusting it, and the topic follows.
    fixture.backend.fail_producer();
    assert!(fixture.published().1);
    let again = fixture.controller.observed_state(&fixture.device_id, owner("again")).await.unwrap();
    assert_eq!(again.runtime.active_source, Some(source));
    assert!(!again.healthy);
    assert!(!fixture.published().1);
    assert_eq!(fixture.backend.state().calls.health, 2);
    fixture.finish().await;
}

#[tokio::test]
async fn an_observer_that_finds_a_restored_live_source_becomes_its_lease() {
    let fixture = Fixture::new("adopt");
    let mut restored =
        snapshot(CameraRuntimeState::Pending, None, Some(video("/tmp/adopt.mov")), Some("com.example.app".to_owned()));
    restored.diagnostic = Some(SafeDiagnostic::new(
        "ios_camera_app_relaunch_required",
        "Relaunch the target app to activate the Camera hook.",
        Vec::new(),
    ));
    fixture.backend.seed(restored);
    assert!(!fixture.retained());

    let observed = fixture.controller.observed_state(&fixture.device_id, owner("adopt")).await.unwrap();
    assert_eq!(observed.runtime.state, CameraRuntimeState::Pending);
    assert!(fixture.retained());
    fixture.expect_lease_count(1);
    fixture.finish().await;
}

#[tokio::test]
async fn an_observer_that_finds_nothing_or_a_still_image_holds_no_lease() {
    let fixture = Fixture::new("no-adopt");
    fixture.controller.observed_state(&fixture.device_id, owner("off")).await.unwrap();
    assert!(!fixture.retained());

    let image = file(CameraSourceKind::Image, "/tmp/no-adopt.png");
    fixture.backend.seed(snapshot(CameraRuntimeState::Active, Some(image), None, Some("com.example.app".to_owned())));
    fixture.controller.observed_state(&fixture.device_id, owner("image")).await.unwrap();
    assert!(!fixture.retained());
    fixture.finish().await;
}

#[tokio::test]
async fn a_request_abandoned_while_it_waits_for_an_observer_never_applies() {
    let fixture = Fixture::new("cancel-wait");
    fixture.backend.health_gate.arm();
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());
    let observed = tokio::spawn(async move { controller.observed_state(&device, owner("read")).await });
    fixture.backend.health_gate.started().await;

    let set = fixture.spawn_set(&video("/tmp/cancel-wait.mov"), "cancel-wait");
    let_others_run().await;
    set.abort();
    assert!(set.await.unwrap_err().is_cancelled());
    fixture.backend.health_gate.resume();
    observed.await.unwrap().unwrap();
    let_others_run().await;

    assert_eq!(fixture.backend.runtime().state, CameraRuntimeState::Off);
    assert_eq!(fixture.published().0, CameraRuntimeState::Off);
    fixture.expect_lease_count(0);
    fixture.finish().await;
}

#[tokio::test]
async fn a_termination_whose_cleanup_fails_publishes_an_unknown_unhealthy_state() {
    let fixture = Fixture::new("cleanup-fail");
    fixture.backend.set_gate.arm();
    let set = fixture.spawn_set(&video("/tmp/cleanup-fail.mov"), "cleanup-fail");
    fixture.backend.set_gate.started().await;
    fixture.backend.state().next_clear_failure =
        Some(TrailError::new(TrailErrorCode::Internal, "The provider could not stop the producer."));
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());
    let cancel = tokio::spawn(async move { controller.cancel(&device, None).await });
    wait_until(|| fixture.controller.is_termination_pending(&fixture.device_id)).await;
    fixture.backend.set_gate.resume();

    cancel.await.unwrap().unwrap_err();
    set.await.unwrap().unwrap_err();
    assert_eq!(fixture.ownership(), None);
    assert_eq!(fixture.published(), (CameraRuntimeState::Failed, false));
    assert_eq!(fixture.published_code().as_deref(), Some(DaemonCameraController::CLEANUP_UNKNOWN_CODE));
    fixture.finish().await;
}

#[tokio::test]
async fn a_device_that_stops_or_boots_again_outside_an_operation_leaves_a_failed_state() {
    let fixture = Fixture::new("device-gone");
    let source = video("/tmp/device-gone.mov");
    fixture.set(&source, "device-gone").await.unwrap();
    assert_eq!(fixture.published().0, CameraRuntimeState::Active);

    // Same boot: nothing changes.
    fixture.observe_catalog(DeviceObservedState::Started, Some("boot-a"));
    fixture.observe_catalog(DeviceObservedState::Started, Some("boot-a"));
    assert!(fixture.published().1);

    // Booted again outside Trail.
    fixture.observe_catalog(DeviceObservedState::Started, Some("boot-b"));
    assert_eq!(fixture.published(), (CameraRuntimeState::Failed, false));
    assert_eq!(fixture.published_code().as_deref(), Some(DaemonCameraController::DEVICE_RESTARTED_CODE));
    // The reboot ended the Session of the retained lease, as a stop does: the lease goes.
    assert_eq!(fixture.ownership(), None);
    fixture.controller.wait_for_device_stop_releases().await;
    fixture.expect_lease_count(0);
    assert_eq!(fixture.backend.runtime().state, CameraRuntimeState::Pending);
    wait_until(|| fixture.backend.subscriber_count() == 0).await;

    // A source started again, then the device stops.
    fixture.set(&source, "device-gone").await.unwrap();
    assert!(fixture.published().1);
    fixture.observe_catalog(DeviceObservedState::Stopped, None);
    let stopped = fixture.controller.states().latest(&fixture.device_id).unwrap();
    assert!(!stopped.healthy);
    assert_eq!(fixture.published_code().as_deref(), Some(DaemonCameraController::DEVICE_STOPPED_CODE));
    // The entry goes and its lease is released, after the provider was asked to stop.
    assert_eq!(fixture.ownership(), None);
    fixture.controller.wait_for_device_stop_releases().await;
    fixture.expect_lease_count(0);
    assert_eq!(fixture.backend.runtime().state, CameraRuntimeState::Pending);
    wait_until(|| fixture.backend.subscriber_count() == 0).await;
    // A later catalog with the device still stopped publishes nothing new.
    fixture.observe_catalog(DeviceObservedState::Stopped, None);
    assert_eq!(fixture.controller.states().latest(&fixture.device_id), Some(stopped));
    fixture.finish().await;
}

#[tokio::test]
async fn a_producer_that_dies_reaches_the_topic_without_a_read_and_its_watch_ends_with_the_lease() {
    let fixture = Fixture::new("producer-dies");
    let source = video("/tmp/producer-dies.mov");
    fixture.set(&source, "producer-dies").await.unwrap();
    assert!(fixture.published().1);
    wait_until(|| fixture.backend.subscriber_count() == 1).await;

    fixture.backend.fail_producer_and_signal();
    wait_until(|| !fixture.published().1).await;
    let failed = fixture.controller.states().latest(&fixture.device_id).unwrap();
    assert_eq!(failed.runtime.state, CameraRuntimeState::Failed);
    assert_eq!(failed.runtime.active_source, Some(source));
    assert_eq!(fixture.backend.state().calls.health, 0);
    assert!(fixture.retained());
    fixture.expect_lease_count(1);

    // Releasing the producer detaches the lease, and its watch with it.
    fixture.controller.release_runtime(&fixture.device_id, owner("release"), None).await.unwrap();
    wait_until(|| fixture.backend.subscriber_count() == 0).await;
    fixture.finish().await;
}

#[tokio::test]
async fn a_producer_change_during_an_operation_is_read_again_when_it_ends() {
    let fixture = Fixture::new("producer-dirty");
    fixture.set(&video("/tmp/producer-dirty.mov"), "producer-dirty").await.unwrap();
    wait_until(|| fixture.backend.subscriber_count() == 1).await;

    // A health read takes its healthy verdict; the producer dies before the read returns.
    fixture.backend.health_after_read_gate.arm();
    let (controller, device) = (fixture.controller.clone(), fixture.device_id.clone());
    let read = tokio::spawn(async move { controller.runtime_health(&device, owner("read"), None).await });
    fixture.backend.health_after_read_gate.started().await;
    fixture.backend.fail_producer_and_signal();
    wait_until(|| fixture.controller.is_producer_health_dirty(&fixture.device_id)).await;
    fixture.backend.health_after_read_gate.resume();
    assert!(read.await.unwrap().unwrap().healthy);

    // The deferred change is not lost: the lease is read again and the topic says failed.
    wait_until(|| !fixture.published().1).await;
    assert_eq!(fixture.published().0, CameraRuntimeState::Failed);
    assert_eq!(fixture.backend.state().calls.health, 2);
    assert!(!fixture.controller.is_producer_health_dirty(&fixture.device_id));
    fixture.expect_lease_count(1);
    fixture.finish().await;
}

#[tokio::test]
async fn an_operation_after_a_device_stop_waits_for_the_late_release_of_the_old_lease() {
    let fixture = Fixture::new("late-release");
    let source = video("/tmp/late-release.mov");
    fixture.set(&source, "late-release").await.unwrap();
    fixture.backend.release_gate.arm();
    fixture.observe_catalog(DeviceObservedState::Stopped, None);
    fixture.backend.release_gate.started().await;

    // The device is back and a new source arrives while the old lease is still releasing.
    let set = fixture.spawn_set(&source, "late-release");
    let_others_run().await;
    assert_eq!(fixture.backend.state().calls.set, 1);
    fixture.backend.release_gate.resume();

    assert_eq!(set.await.unwrap().unwrap().report.current.state, CameraRuntimeState::Active);
    fixture.controller.wait_for_device_stop_releases().await;
    // The late release ran before the new producer, never after it.
    assert_eq!(fixture.backend.runtime().state, CameraRuntimeState::Active);
    assert!(fixture.retained());
    fixture.expect_lease_count(1);
    fixture.finish().await;
}

#[tokio::test]
async fn a_backend_without_producer_events_leaves_the_topic_to_operations() {
    let fixture = Fixture::with_producer_events("no-events", false);
    let result = fixture.set(&webcam("camera-1"), "no-events").await.unwrap();
    assert_eq!(result.report.current.state, CameraRuntimeState::Active);
    assert!(fixture.retained());
    assert_eq!(fixture.backend.subscriber_count(), 0);
    fixture.finish().await;
}
