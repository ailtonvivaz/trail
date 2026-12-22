use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenStreamEpoch;
use trail_stream::ScreenStreamProducerMetricsRecorder;

use crate::stream::*;
use crate::test_support::surface;

const UDID: &str = "00000000-0000-0000-0000-000000000001";
const HANG_GUARD: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Failure {
    FrameworkAbsent,
    SelectorAbsent,
    DeviceAbsent,
    SurfaceAbsent,
    SelectorChanged,
}

struct Descriptor(usize);

struct Runtime {
    failure: Option<Failure>,
    descriptors: Vec<Arc<Descriptor>>,
    surface: Surface,
    unregistrations: AtomicUsize,
    active_registrations: AtomicUsize,
    registering: AtomicBool,
    frame_callbacks: Mutex<Vec<Option<FramebufferCallback>>>,
    surface_requires_registration: bool,
    invoke_frame_on_register: bool,
}

impl Runtime {
    fn new(failure: Option<Failure>, count: usize, requires_registration: bool, invoke_on_register: bool) -> Arc<Self> {
        Arc::new(Self {
            failure,
            descriptors: (0..count).map(|index| Arc::new(Descriptor(index))).collect(),
            surface: surface(4, 3, [0, 0, 0, 255]),
            unregistrations: AtomicUsize::new(0),
            active_registrations: AtomicUsize::new(0),
            registering: AtomicBool::new(false),
            frame_callbacks: Mutex::new(vec![None; count]),
            surface_requires_registration: requires_registration,
            invoke_frame_on_register: invoke_on_register,
        })
    }

    fn plain(failure: Option<Failure>, count: usize) -> Arc<Self> {
        Self::new(failure, count, false, false)
    }

    fn emit(&self, index: usize) {
        let callback = self.frame_callbacks.lock().unwrap()[index].clone();
        if let Some(callback) = callback {
            callback();
        }
    }

    fn unregisters(&self) -> usize {
        self.unregistrations.load(Ordering::SeqCst)
    }

    fn active(&self) -> usize {
        self.active_registrations.load(Ordering::SeqCst)
    }

    fn index(object: &RuntimeObject) -> usize {
        object.downcast_ref::<Descriptor>().expect("a descriptor").0
    }
}

fn capability(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message.to_owned())
}

impl SimulatorKitFramebufferRuntime for Runtime {
    fn load_frameworks(&self) -> TrailResult<String> {
        if self.failure == Some(Failure::FrameworkAbsent) {
            return Err(capability("Injected missing CoreSimulator framework."));
        }
        Ok("/Injected/Xcode/Contents/Developer".to_owned())
    }

    fn resolve_device(&self, _: &str, _: &str) -> TrailResult<Option<RuntimeObject>> {
        match self.failure {
            Some(Failure::SelectorAbsent) => Err(capability("Injected missing service-context selector.")),
            Some(Failure::DeviceAbsent) => Ok(None),
            _ => Ok(Some(Arc::new(()))),
        }
    }

    fn device_state(&self, _: &RuntimeObject) -> TrailResult<String> {
        Ok("Booted".to_owned())
    }

    fn io_client(&self, _: &RuntimeObject) -> TrailResult<RuntimeObject> {
        Ok(Arc::new(()))
    }

    fn framebuffer_descriptors(&self, _: &RuntimeObject) -> TrailResult<Vec<RuntimeObject>> {
        if self.failure == Some(Failure::SelectorChanged) {
            return Err(capability("Injected changed framebuffer descriptor selector."));
        }
        Ok(self.descriptors.iter().map(|descriptor| descriptor.clone() as RuntimeObject).collect())
    }

    fn identifier(&self, descriptor: &RuntimeObject) -> String {
        Self::index(descriptor).to_string()
    }

    fn framebuffer_surface(&self, _: &RuntimeObject) -> TrailResult<Option<Surface>> {
        if self.failure == Some(Failure::SurfaceAbsent) || (self.surface_requires_registration && self.active() == 0) {
            return Ok(None);
        }
        Ok(Some(self.surface.clone()))
    }

    fn register_callbacks(
        &self,
        descriptor: &RuntimeObject,
        _: &CallbackQueue,
        frame_changed: FramebufferCallback,
        _: FramebufferCallback,
    ) -> TrailResult<RuntimeRegistration> {
        self.active_registrations.fetch_add(1, Ordering::SeqCst);
        self.frame_callbacks.lock().unwrap()[Self::index(descriptor)] = Some(frame_changed.clone());
        if self.invoke_frame_on_register {
            self.registering.store(true, Ordering::SeqCst);
            frame_changed();
            self.registering.store(false, Ordering::SeqCst);
        }
        Ok(Box::new(()))
    }

    fn unregister_callbacks(&self, descriptor: &RuntimeObject, _: &RuntimeRegistration) -> TrailResult<()> {
        self.unregistrations.fetch_add(1, Ordering::SeqCst);
        self.active_registrations.fetch_sub(1, Ordering::SeqCst);
        self.frame_callbacks.lock().unwrap()[Self::index(descriptor)] = None;
        Ok(())
    }
}

fn backend(
    runtime: &Arc<Runtime>,
    metrics: &Arc<ScreenStreamProducerMetricsRecorder>,
) -> SimulatorKitFramebufferBackend {
    SimulatorKitFramebufferBackend::with_runtime(ContinuousRuntimeClock::shared(), metrics.clone(), runtime.clone())
}

fn recorder() -> (Arc<ScreenStreamProducerMetricsRecorder>, ScreenStreamEpoch) {
    let metrics = Arc::new(ScreenStreamProducerMetricsRecorder::new());
    let epoch = ScreenStreamEpoch::new(1).unwrap();
    metrics.begin_epoch(epoch);
    (metrics, epoch)
}

#[test]
fn private_framework_and_selector_drift_fail_as_typed_capabilities() {
    for (failure, code) in [
        (Failure::FrameworkAbsent, TrailErrorCode::CapabilityUnavailable),
        (Failure::SelectorAbsent, TrailErrorCode::CapabilityUnavailable),
        (Failure::DeviceAbsent, TrailErrorCode::DeviceNotFound),
        (Failure::SelectorChanged, TrailErrorCode::CapabilityUnavailable),
    ] {
        let runtime = Runtime::plain(Some(failure), 1);
        let backend = backend(&runtime, &Arc::default());
        let queue = media_queue("framebuffer-backend-failure-test");
        let result = backend.connect(UDID, &queue).and_then(|connection| connection.descriptors());
        let error = result.expect_err("an injected failure");
        assert_eq!((error.code, error.retryable), (code, false), "{failure:?}");
    }
}

#[test]
fn callback_and_source_gauges_mirror_live_registrations() {
    let runtime = Runtime::plain(None, 2);
    let (metrics, epoch) = recorder();
    let queue = media_queue("framebuffer-backend-gauge-test");
    let connection = backend(&runtime, &metrics).connect(UDID, &queue).unwrap();
    let gauges = || {
        let statistics = metrics.snapshot(epoch);
        (statistics.active_source_count, statistics.registered_framebuffer_callback_count)
    };
    assert_eq!(gauges(), (1, 0));

    let descriptors = connection.descriptors().unwrap();
    assert_eq!(descriptors.len(), 2);
    let registrations: Vec<_> = descriptors
        .iter()
        .map(|descriptor| connection.register(descriptor, Arc::new(|| {}), Arc::new(|| {})).unwrap())
        .collect();
    assert_eq!(gauges().1, 2);

    connection.unregister(&registrations[0]);
    assert_eq!(gauges().1, 1);
    assert_eq!(runtime.unregisters(), 1);

    connection.close();
    connection.close();
    assert_eq!(gauges(), (0, 0));
    assert_eq!(runtime.unregisters(), 2);
}

#[test]
fn a_synchronous_registration_callback_materializes_the_first_surface() {
    let runtime = Runtime::new(None, 1, true, true);
    let (metrics, epoch) = recorder();
    let queue = media_queue("framebuffer-backend-reentrant-test");
    let source =
        IosSimulatorFramebufferSource::with_backend(UDID, queue.clone(), Arc::new(backend(&runtime, &metrics)));
    let during_registration = Arc::new(Mutex::new(Vec::new()));
    let (received, watched) = (during_registration.clone(), runtime.clone());
    source
        .start(
            Arc::new(move |_| received.lock().unwrap().push(watched.registering.load(Ordering::SeqCst))),
            Arc::new(|error| panic!("unexpected terminal error: {error:?}")),
        )
        .unwrap();
    queue.exec_sync(|| {});

    let frames = during_registration.lock().unwrap().clone();
    assert!(!frames.is_empty());
    assert!(frames.iter().all(|registering| !registering));
    assert_eq!(runtime.active(), 1);
    let statistics = metrics.snapshot(epoch);
    assert_eq!(statistics.active_source_count, 1);
    assert_eq!(statistics.registered_framebuffer_callback_count, 1);

    source.stop();
    let statistics = metrics.snapshot(epoch);
    assert_eq!(statistics.active_source_count, 0);
    assert_eq!(statistics.registered_framebuffer_callback_count, 0);
    assert_eq!(runtime.active(), 0);
    assert_eq!(runtime.unregisters(), 1);
}

#[test]
fn frame_callbacks_are_bounded_and_deliver_only_the_latest() {
    let runtime = Runtime::plain(None, 2);
    let queue = media_queue("framebuffer-backend-coalescing-test");
    let connection = backend(&runtime, &Arc::default()).connect(UDID, &queue).unwrap();
    let descriptors = connection.descriptors().unwrap();
    assert_eq!(descriptors.len(), 2);

    let events = Arc::new(Mutex::new(Vec::new()));
    let (latest, latest_delivered) = mpsc::channel();
    let (first_events, emitter) = (events.clone(), runtime.clone());
    let deliveries = AtomicUsize::new(0);
    connection
        .register(
            &descriptors[0],
            Arc::new(move || {
                first_events.lock().unwrap().push("first");
                if deliveries.fetch_add(1, Ordering::SeqCst) == 0 {
                    for index in 0..1_000 {
                        emitter.emit(index % 2);
                    }
                    emitter.emit(1);
                }
            }),
            Arc::new(|| {}),
        )
        .unwrap();
    let second_events = events.clone();
    connection
        .register(
            &descriptors[1],
            Arc::new(move || {
                second_events.lock().unwrap().push("latest");
                // The receiver outlives every delivery the test looks at.
                let _ = latest.send(());
            }),
            Arc::new(|| {}),
        )
        .unwrap();

    let (release, released) = mpsc::channel::<()>();
    let (blocked, queue_blocked) = mpsc::channel();
    queue.exec_async(move || {
        blocked.send(()).unwrap();
        released.recv_timeout(HANG_GUARD).unwrap();
    });
    queue_blocked.recv_timeout(HANG_GUARD).unwrap();

    for index in 0..1_000 {
        runtime.emit(1 - index % 2);
    }
    runtime.emit(0);
    let tail = events.clone();
    queue.exec_async(move || tail.lock().unwrap().push("queue-tail"));
    release.send(()).unwrap();
    latest_delivered.recv_timeout(HANG_GUARD).unwrap();
    queue.exec_sync(|| {});

    assert_eq!(*events.lock().unwrap(), ["first", "queue-tail", "latest"]);
    connection.close();
}

#[test]
fn an_absent_surface_fails_typed_and_leaves_no_source() {
    let runtime = Runtime::plain(Some(Failure::SurfaceAbsent), 1);
    let (metrics, epoch) = recorder();
    let queue = media_queue("framebuffer-backend-absent-surface-test");
    let source = IosSimulatorFramebufferSource::with_backend(UDID, queue, Arc::new(backend(&runtime, &metrics)));
    let error = source.start(Arc::new(|_| {}), Arc::new(|_| {})).expect_err("a startup failure");
    assert_eq!((error.code, error.retryable), (TrailErrorCode::DeviceChanged, true));
    let statistics = metrics.snapshot(epoch);
    assert_eq!(statistics.active_source_count, 0);
    assert_eq!(statistics.registered_framebuffer_callback_count, 0);
    assert_eq!(runtime.active(), 0);
    assert_eq!(runtime.unregisters(), 1);
}
