use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace};
use trail_tools::{CameraFrameRect, CameraPreviewFormat, CameraPreviewOrigin, CameraSourceKind};

use super::*;
use crate::camera_diagnostics::PRODUCER_FAILED_CODE;
use crate::camera_frame_composer::{CameraFrameFit, CameraPixelRect};
use crate::camera_registry::IosSimulatorCameraProviderRegistry;
use crate::camera_webcam_producer::CameraWebcamProducerState;

#[derive(Default)]
struct Counts {
    prepares: AtomicUsize,
    starts: AtomicUsize,
    stops: AtomicUsize,
}

impl Counts {
    /// Prepares, starts and stops.
    fn read(&self) -> (usize, usize, usize) {
        let read = |count: &AtomicUsize| count.load(Ordering::SeqCst);
        (read(&self.prepares), read(&self.starts), read(&self.stops))
    }
}

#[derive(Default)]
struct ScriptedProducer {
    counts: Counts,
    start_failures: Mutex<VecDeque<Option<&'static str>>>,
}

impl ScriptedProducer {
    fn new(start_failures: &[Option<&'static str>]) -> Arc<Self> {
        Arc::new(Self { counts: Counts::default(), start_failures: Mutex::new(start_failures.to_vec().into()) })
    }
}

#[async_trait]
impl CameraFrameProducing for ScriptedProducer {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        self.counts.prepares.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        self.counts.starts.fetch_add(1, Ordering::SeqCst);
        match self.start_failures.lock().unwrap().pop_front().flatten() {
            Some(message) => Err(failed(message)),
            None => Ok(()),
        }
    }

    async fn stop(&self) {
        self.counts.stops.fetch_add(1, Ordering::SeqCst);
    }

    fn health(&self) -> CameraProducerHealth {
        CameraProducerHealth::Running { last_frame_at: None }
    }
}

/// A producer that fails on its own, as an unplugged Mac camera does.
struct FaultingProducer {
    signal: ChangeSignal<()>,
    state: Mutex<CameraProducerHealth>,
}

impl FaultingProducer {
    fn new() -> Arc<Self> {
        Arc::new(Self { signal: ChangeSignal::new(), state: Mutex::new(CameraProducerHealth::Idle) })
    }

    fn fail(&self, message: &str) {
        *self.state.lock().unwrap() = CameraProducerHealth::Failed(message.to_owned());
        self.signal.notify_all();
    }
}

#[async_trait]
impl CameraFrameProducing for FaultingProducer {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        *self.state.lock().unwrap() = CameraProducerHealth::Running { last_frame_at: None };
        Ok(())
    }

    async fn stop(&self) {
        *self.state.lock().unwrap() = CameraProducerHealth::Idle;
    }

    fn health(&self) -> CameraProducerHealth {
        self.state.lock().unwrap().clone()
    }

    fn health_changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }
}

struct PublishingProducer {
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
}

#[async_trait]
impl CameraFrameProducing for PublishingProducer {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        let (width, height) = (self.geometry.width as usize, self.geometry.height as usize);
        let pixels: Vec<u8> = (0..width * height).flat_map(|index| [((index * 4) % 251) as u8, 64, 128, 255]).collect();
        self.arena.publish(width, height, &pixels)?;
        Ok(())
    }

    async fn stop(&self) {}

    fn health(&self) -> CameraProducerHealth {
        CameraProducerHealth::Running { last_frame_at: None }
    }
}

fn failed(message: &str) -> IosCameraRuntimeError {
    IosCameraRuntimeError::ProducerFailed(message.to_owned())
}

fn runtime(producers: Vec<Producer>) -> IosSimulatorCameraRuntime {
    let queue = Mutex::new(VecDeque::from(producers));
    IosSimulatorCameraRuntime::new(Arc::new(move |_: &IosCameraRuntimeSource, _, _| {
        queue.lock().unwrap().pop_front().ok_or_else(|| failed("No scripted producer"))
    }))
}

fn webcam(device_id: Option<&str>, fit: CameraFrameFit, mirror: bool) -> IosCameraRuntimeSource {
    IosCameraRuntimeSource::Webcam { device_id: device_id.map(str::to_owned), fit, mirror }
}

fn image(path: std::path::PathBuf) -> IosCameraRuntimeSource {
    IosCameraRuntimeSource::Image { file_path: path, fit: CameraFrameFit::Contain, mirror: false }
}

fn small() -> CameraPixelGeometry {
    CameraPixelGeometry::new(4, 3, None).unwrap()
}

#[tokio::test]
async fn prepare_has_no_effect_and_commit_replaces_the_producer() {
    let first = ScriptedProducer::new(&[]);
    let runtime = runtime(vec![first.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let source = image(directory.path().join("one.png"));

    let token = runtime.prepare(source.clone(), small(), directory.path().join("camera.frame")).await.unwrap();
    assert_eq!(first.counts.read(), (1, 0, 0));

    let snapshot = runtime.commit(token, true).await.unwrap();
    assert_eq!(snapshot.phase, IosCameraRuntimePhase::Running);
    assert_eq!(snapshot.source, Some(source));
    assert_eq!(snapshot.generation, 1);
    assert_eq!(first.counts.read(), (1, 1, 0));
}

#[tokio::test]
async fn a_failed_replacement_restores_the_previous_producer() {
    let first = ScriptedProducer::new(&[]);
    let failing = ScriptedProducer::new(&[Some("candidate")]);
    let runtime = runtime(vec![first.clone(), failing.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let frame = directory.path().join("camera.frame");
    let first_source = webcam(Some("first"), CameraFrameFit::Contain, false);
    let second_source = webcam(Some("second"), CameraFrameFit::Cover, false);

    let token = runtime.prepare(first_source.clone(), small(), &frame).await.unwrap();
    runtime.commit(token, true).await.unwrap();
    let token = runtime.prepare(second_source, small(), &frame).await.unwrap();
    assert_eq!(runtime.commit(token, true).await, Err(failed("candidate")));

    let snapshot = runtime.health();
    assert_eq!(snapshot.phase, IosCameraRuntimePhase::Running);
    assert_eq!(snapshot.source, Some(first_source));
    assert_eq!(first.counts.read(), (1, 2, 1));
    assert_eq!(failing.counts.read(), (1, 1, 1));
}

#[tokio::test]
async fn a_failed_rollback_is_terminal_and_reports_both_errors() {
    let first = ScriptedProducer::new(&[None, Some("restore")]);
    let failing = ScriptedProducer::new(&[Some("candidate")]);
    let runtime = runtime(vec![first, failing]);
    let directory = tempfile::tempdir().unwrap();
    let frame = directory.path().join("camera.frame");

    let token = runtime.prepare(webcam(Some("first"), CameraFrameFit::Contain, false), small(), &frame).await.unwrap();
    runtime.commit(token, true).await.unwrap();
    let token = runtime.prepare(webcam(Some("second"), CameraFrameFit::Contain, false), small(), &frame).await.unwrap();

    let error = runtime.commit(token, true).await.unwrap_err();
    let IosCameraRuntimeError::RollbackFailed { operation, rollback } = error else {
        panic!("unexpected Camera error: {error}");
    };
    assert!(operation.contains("candidate"));
    assert!(rollback.contains("restore"));
    let snapshot = runtime.health();
    assert_eq!(snapshot.phase, IosCameraRuntimePhase::Failed);
    assert_eq!(snapshot.source, None);
}

#[tokio::test]
async fn release_restart_rollback_and_clear_are_idempotent() {
    let producer = ScriptedProducer::new(&[]);
    let unused = ScriptedProducer::new(&[]);
    let runtime = runtime(vec![producer.clone(), unused.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let frame = directory.path().join("camera.frame");
    let source = IosCameraRuntimeSource::Video {
        file_path: directory.path().to_owned(),
        fit: CameraFrameFit::Contain,
        mirror: false,
    };

    let token = runtime.prepare(source, small(), &frame).await.unwrap();
    runtime.commit(token, true).await.unwrap();
    assert_eq!(runtime.release().await.phase, IosCameraRuntimePhase::Released);
    assert_eq!(runtime.release().await.phase, IosCameraRuntimePhase::Released);
    assert_eq!(runtime.restart().await.unwrap().phase, IosCameraRuntimePhase::Running);

    let token = runtime.prepare(webcam(None, CameraFrameFit::Contain, false), small(), &frame).await.unwrap();
    runtime.rollback(token).await;
    runtime.rollback(token).await;
    assert_eq!(runtime.clear().await.phase, IosCameraRuntimePhase::Off);
    assert_eq!(runtime.clear().await.phase, IosCameraRuntimePhase::Off);
    assert!(producer.counts.read().2 >= 3);
    assert_eq!(unused.counts.read().2, 1);
}

#[tokio::test]
async fn preview_and_codes_read_the_active_arena() {
    let runtime = IosSimulatorCameraRuntime::new(Arc::new(|_: &IosCameraRuntimeSource, geometry, arena| {
        Ok(Arc::new(PublishingProducer { geometry, arena }) as Producer)
    }));
    let directory = tempfile::tempdir().unwrap();
    let geometry = CameraPixelGeometry::new(4, 2, Some(CameraPixelRect::new(1, 0, 2, 2))).unwrap();

    let any = CameraPreviewRequest::new(None, CameraPreviewFormat::Png).unwrap();
    assert_eq!(runtime.preview(any).await.unwrap(), None);
    assert_eq!(runtime.read_codes().await.unwrap(), None);
    let token = runtime
        .prepare(webcam(None, CameraFrameFit::Contain, false), geometry, directory.path().join("camera.frame"))
        .await
        .unwrap();
    runtime.commit(token, true).await.unwrap();

    let request = CameraPreviewRequest::new(Some(2), CameraPreviewFormat::Png).unwrap();
    let preview = runtime.preview(request).await.unwrap().unwrap();
    assert_eq!((preview.width, preview.height), (2, 1));
    assert_eq!(preview.origin, CameraPreviewOrigin::InjectedSource);
    assert_eq!(preview.safe_area, CameraFrameRect { x: 1, y: 0, width: 1, height: 1 });
    assert!(preview.data.starts_with(&[0x89, 0x50, 0x4E, 0x47]));
    assert_eq!(runtime.read_codes().await.unwrap(), Some(Vec::new()));
}

#[tokio::test]
async fn the_active_producers_failure_reaches_the_health_signal() {
    let producer = FaultingProducer::new();
    let runtime = runtime(vec![producer.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let token = runtime
        .prepare(webcam(None, CameraFrameFit::Contain, false), small(), directory.path().join("camera.frame"))
        .await
        .unwrap();
    let mut signals = runtime.health_changes();
    runtime.commit(token, true).await.unwrap();
    assert_eq!(producer.signal.observer_count(), 1);

    producer.fail("camera unplugged");
    assert!(signals.next().await.is_some());
    let snapshot = runtime.health();
    assert_eq!(snapshot.phase, IosCameraRuntimePhase::Running);
    assert_eq!(snapshot.health, CameraProducerHealth::Failed("camera unplugged".to_owned()));

    // Clearing stops relaying the producer: its stream is dropped.
    runtime.clear().await;
    for _ in 0..1_000 {
        if producer.signal.observer_count() == 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(producer.signal.observer_count(), 0);
}

#[tokio::test]
async fn the_registrys_producer_health_is_the_health_read_without_the_probe() {
    let producer = FaultingProducer::new();
    let runtime = runtime(vec![producer.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let token = runtime
        .prepare(webcam(None, CameraFrameFit::Contain, false), small(), directory.path().join("camera.frame"))
        .await
        .unwrap();
    runtime.commit(token, true).await.unwrap();
    let registry = IosSimulatorCameraProviderRegistry::new(Arc::new(move |_: &DeviceId| runtime.clone()), None);
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "camera-health").unwrap();

    let mut signals = registry.producer_health_signals(&device_id);
    let before = registry.producer_health(&device_id, None).await.unwrap();
    assert!(before.healthy);
    assert_eq!(before.runtime.diagnostic, None);

    producer.fail("camera unplugged");
    assert!(signals.next().await.is_some());
    let after = registry.producer_health(&device_id, None).await.unwrap();
    assert!(!after.healthy);
    assert_eq!(after.runtime.pending_source.map(|source| source.kind), Some(CameraSourceKind::Webcam));
    let diagnostic = after.runtime.diagnostic.unwrap();
    assert_eq!(diagnostic.code, PRODUCER_FAILED_CODE);
    assert_eq!(diagnostic.message, "camera unplugged");
}

#[tokio::test]
async fn webcam_health_signals_its_own_failure_and_recovery_never_a_stop() {
    let state = CameraWebcamProducerState::default();
    let mut signals = state.signal.changes(None);

    state.record_failure("before start".to_owned());
    state.record_frame();
    assert_eq!(state.read(), CameraProducerHealth::Idle);

    state.set_running();
    state.record_failure("Host camera 'Desk' was disconnected".to_owned());
    assert!(signals.next().await.is_some());
    // The session stopping after the error keeps the first, more precise failure.
    state.record_failure("Host camera capture stopped".to_owned());
    assert_eq!(state.read(), CameraProducerHealth::Failed("Host camera 'Desk' was disconnected".to_owned()));

    state.record_frame();
    assert!(signals.next().await.is_some());
    assert!(matches!(state.read(), CameraProducerHealth::Running { .. }));

    state.set_idle();
    state.record_failure("Host camera capture stopped".to_owned());
    assert_eq!(state.read(), CameraProducerHealth::Idle);
}

#[tokio::test]
async fn live_sources_wait_in_standby_until_the_app_captures() {
    let webcam_producer = ScriptedProducer::new(&[]);
    let still = ScriptedProducer::new(&[]);
    let runtime = runtime(vec![webcam_producer.clone(), still.clone()]);
    let directory = tempfile::tempdir().unwrap();
    let frame = directory.path().join("camera.frame");

    let token = runtime.prepare(webcam(Some("builtin"), CameraFrameFit::Cover, true), small(), &frame).await.unwrap();
    let armed = runtime.commit(token, false).await.unwrap();
    assert_eq!(armed.phase, IosCameraRuntimePhase::Standby);
    assert_eq!(webcam_producer.counts.read(), (1, 0, 0));

    assert_eq!(runtime.set_capture_demanded(true).await.phase, IosCameraRuntimePhase::Running);
    assert_eq!(webcam_producer.counts.read(), (1, 1, 0));
    assert_eq!(runtime.set_capture_demanded(false).await.phase, IosCameraRuntimePhase::Standby);
    assert_eq!(webcam_producer.counts.read(), (1, 1, 1));

    // A still image is published at once even when no start was asked for.
    let token = runtime.prepare(image(directory.path().join("still.png")), small(), &frame).await.unwrap();
    assert_eq!(runtime.commit(token, false).await.unwrap().phase, IosCameraRuntimePhase::Running);
    assert_eq!(still.counts.read(), (1, 1, 0));
}
