use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenStreamEpoch;
use trail_stream::ScreenStreamProducerMetricsRecorder;

use crate::stream::*;
use crate::test_support::{fill, surface};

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
    surface: Mutex<Option<Surface>>,
    surface_reads: AtomicUsize,
    /// Runs once, in the middle of a surface read.
    during_read: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    unregistrations: AtomicUsize,
    active_registrations: AtomicUsize,
    registering: AtomicBool,
    frame_callbacks: Mutex<Vec<Option<FramebufferCallback>>>,
    topology_callbacks: Mutex<Vec<Option<FramebufferCallback>>>,
    surface_requires_registration: bool,
    invoke_frame_on_register: bool,
}

impl Runtime {
    fn new(failure: Option<Failure>, count: usize, requires_registration: bool, invoke_on_register: bool) -> Arc<Self> {
        Arc::new(Self {
            failure,
            descriptors: (0..count).map(|index| Arc::new(Descriptor(index))).collect(),
            surface: Mutex::new(Some(surface(4, 3, [0, 0, 0, 255]))),
            surface_reads: AtomicUsize::new(0),
            during_read: Mutex::default(),
            unregistrations: AtomicUsize::new(0),
            active_registrations: AtomicUsize::new(0),
            registering: AtomicBool::new(false),
            frame_callbacks: Mutex::new(vec![None; count]),
            topology_callbacks: Mutex::new(vec![None; count]),
            surface_requires_registration: requires_registration,
            invoke_frame_on_register: invoke_on_register,
        })
    }

    fn plain(failure: Option<Failure>, count: usize) -> Arc<Self> {
        Self::new(failure, count, false, false)
    }

    /// The display draws a picture into its surface.
    fn draw(&self, index: usize) {
        fill(self.surface.lock().unwrap().as_ref().expect("a surface"), [0, 0, 255, 255]);
        self.emit(index);
    }

    fn emit(&self, index: usize) {
        let callback = self.frame_callbacks.lock().unwrap()[index].clone();
        if let Some(callback) = callback {
            callback();
        }
    }

    /// Another surface takes the place of the display's, and SimulatorKit says so.
    fn replace_surface(&self, index: usize, surface: Surface) {
        *self.surface.lock().unwrap() = Some(surface);
        let callback = self.topology_callbacks.lock().unwrap()[index].clone();
        callback.expect("a registered display")();
    }

    fn surface_reads(&self) -> usize {
        self.surface_reads.load(Ordering::SeqCst)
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
        self.surface_reads.fetch_add(1, Ordering::SeqCst);
        if self.failure == Some(Failure::SurfaceAbsent) || (self.surface_requires_registration && self.active() == 0) {
            return Ok(None);
        }
        let surface = self.surface.lock().unwrap().clone();
        let during_read = self.during_read.lock().unwrap().take();
        if let Some(during_read) = during_read {
            during_read();
        }
        Ok(surface)
    }

    fn register_callbacks(
        &self,
        descriptor: &RuntimeObject,
        _: &CallbackQueue,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<RuntimeRegistration> {
        self.active_registrations.fetch_add(1, Ordering::SeqCst);
        self.frame_callbacks.lock().unwrap()[Self::index(descriptor)] = Some(frame_changed.clone());
        self.topology_callbacks.lock().unwrap()[Self::index(descriptor)] = Some(topology_changed);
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
        self.topology_callbacks.lock().unwrap()[Self::index(descriptor)] = None;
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

#[test]
fn a_surface_is_read_once_until_another_takes_its_place() {
    let runtime = Runtime::plain(None, 1);
    let queue = media_queue("framebuffer-backend-known-surface-test");
    let connection = backend(&runtime, &Arc::default()).connect(UDID, &queue).unwrap();
    let descriptor = connection.descriptors().unwrap().remove(0);
    let frames = |count: usize| -> Vec<_> {
        (0..count).map(|_| connection.current_frame(&descriptor).map(|frame| (frame.width, frame.height))).collect()
    };

    // Nothing tells when the surface of a display without callbacks changes.
    assert_eq!(frames(2), [Some((4, 3)); 2]);
    assert_eq!(runtime.surface_reads(), 2);

    let registration = connection.register(&descriptor, Arc::new(|| {}), Arc::new(|| {})).unwrap();
    assert_eq!(frames(3), [Some((4, 3)); 3]);
    assert_eq!(runtime.surface_reads(), 3);

    runtime.replace_surface(0, surface(3, 4, [0, 0, 0, 255]));
    assert_eq!(frames(3), [Some((3, 4)); 3]);
    assert_eq!(runtime.surface_reads(), 4);

    connection.unregister(&registration);
    assert_eq!(frames(2), [Some((3, 4)); 2]);
    assert_eq!(runtime.surface_reads(), 6);
    connection.close();
    assert_eq!(frames(1), [None]);
}

#[test]
fn a_surface_replaced_while_it_was_being_read_is_read_again() {
    let runtime = Runtime::plain(None, 1);
    let queue = media_queue("framebuffer-backend-replaced-surface-test");
    let connection = backend(&runtime, &Arc::default()).connect(UDID, &queue).unwrap();
    let descriptor = connection.descriptors().unwrap().remove(0);
    connection.register(&descriptor, Arc::new(|| {}), Arc::new(|| {})).unwrap();
    let replaced = runtime.clone();
    *runtime.during_read.lock().unwrap() =
        Some(Box::new(move || replaced.replace_surface(0, surface(3, 4, [0, 0, 0, 255]))));

    let widths: Vec<_> = (0..3).map(|_| connection.current_frame(&descriptor).unwrap().width).collect();

    assert_eq!(widths, [4, 3, 3]);
    assert_eq!(runtime.surface_reads(), 2);
}

#[test]
fn a_display_without_a_surface_is_asked_again_when_it_draws() {
    let runtime = Runtime::plain(None, 1);
    *runtime.surface.lock().unwrap() = None;
    let queue = media_queue("framebuffer-backend-unused-display-test");
    let connection = backend(&runtime, &Arc::default()).connect(UDID, &queue).unwrap();
    let descriptor = connection.descriptors().unwrap().remove(0);
    connection.register(&descriptor, Arc::new(|| {}), Arc::new(|| {})).unwrap();
    let widths =
        || -> Vec<_> { (0..3).map(|_| connection.current_frame(&descriptor).map(|frame| frame.width)).collect() };

    assert_eq!(widths(), [None; 3]);
    assert_eq!(runtime.surface_reads(), 1);

    *runtime.surface.lock().unwrap() = Some(surface(4, 3, [0, 0, 0, 255]));
    runtime.draw(0);
    assert_eq!(widths(), [Some(4); 3]);
    runtime.draw(0);
    assert_eq!(widths(), [Some(4); 3]);
    assert_eq!(runtime.surface_reads(), 2);
}

#[test]
fn a_surface_replaced_without_notice_is_read_again_at_the_next_frame() {
    let runtime = Runtime::plain(None, 1);
    let queue = media_queue("framebuffer-backend-silent-replacement-test");
    let connection = backend(&runtime, &Arc::default()).connect(UDID, &queue).unwrap();
    let descriptor = connection.descriptors().unwrap().remove(0);
    connection.register(&descriptor, Arc::new(|| {}), Arc::new(|| {})).unwrap();
    let width = || connection.current_frame(&descriptor).unwrap().width;

    for _ in 0..3 {
        runtime.draw(0);
        assert_eq!(width(), 4);
    }
    assert_eq!(runtime.surface_reads(), 1);

    *runtime.surface.lock().unwrap() = Some(surface(3, 4, [0, 0, 0, 255]));
    runtime.draw(0);
    assert_eq!(width(), 3);
    assert_eq!(runtime.surface_reads(), 2);
}

/// The stall watchdog asks for the screen because callbacks may have stopped, and then nothing else
/// says that the surface is another one.
#[test]
fn whoever_asks_for_the_screen_gets_the_surface_on_it_now() {
    let runtime = Runtime::plain(None, 1);
    let queue = media_queue("framebuffer-backend-asked-frame-test");
    let source =
        IosSimulatorFramebufferSource::with_backend(UDID, queue.clone(), Arc::new(backend(&runtime, &Arc::default())));
    let widths = Arc::new(Mutex::new(Vec::new()));
    let received = widths.clone();
    source
        .start(
            Arc::new(move |frame| received.lock().unwrap().push(frame.width)),
            Arc::new(|error| panic!("unexpected terminal error: {error:?}")),
        )
        .unwrap();

    *runtime.surface.lock().unwrap() = Some(surface(3, 4, [0, 0, 0, 255]));
    source.request_current_frame();
    queue.exec_sync(|| {});

    assert_eq!(*widths.lock().unwrap(), [4, 3]);
    source.stop();
}
