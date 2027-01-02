use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DevicePhysicalOrientation, ScreenStreamEpoch};

use crate::stream::*;
use crate::test_support::{frame_of, geometry, pixel_size, surface};

pub(super) fn frame(identifier: &str, width: usize, height: usize, seed: u32) -> IosSimulatorFramebuffer {
    frame_of(identifier, surface(width, height, [0, 0, 0, 255]), seed, u64::from(seed))
}

#[derive(Clone)]
struct Callback {
    identifier: String,
    frame: FramebufferCallback,
    topology: FramebufferCallback,
}

#[derive(Default)]
struct State {
    descriptors: Vec<String>,
    frames: HashMap<String, IosSimulatorFramebuffer>,
    callbacks: HashMap<String, Callback>,
    close_count: usize,
    descriptor_read_count: usize,
    register_count: usize,
    descriptor_error: Option<TrailError>,
}

#[derive(Default)]
pub(super) struct FakeConnection {
    state: Mutex<State>,
}

impl FakeConnection {
    pub(super) fn new(frames: &[IosSimulatorFramebuffer]) -> Arc<Self> {
        let connection = Arc::new(Self::default());
        {
            let mut state = connection.state.lock().unwrap();
            state.descriptors = frames.iter().map(|frame| frame.descriptor.identifier.clone()).collect();
            state.frames = frames.iter().map(|frame| (frame.descriptor.identifier.clone(), frame.clone())).collect();
        }
        connection
    }

    fn active_registrations(&self) -> usize {
        self.state.lock().unwrap().callbacks.len()
    }

    pub(super) fn close_count(&self) -> usize {
        self.state.lock().unwrap().close_count
    }

    pub(super) fn read_count(&self) -> usize {
        self.state.lock().unwrap().descriptor_read_count
    }

    pub(super) fn register_count(&self) -> usize {
        self.state.lock().unwrap().register_count
    }

    fn frame_callbacks(state: &State, identifier: &str) -> Vec<FramebufferCallback> {
        state
            .callbacks
            .values()
            .filter(|callback| callback.identifier == identifier)
            .map(|callback| callback.frame.clone())
            .collect()
    }

    fn emit_seed(&self, identifier: &str, seed: u32) {
        let callbacks = {
            let mut state = self.state.lock().unwrap();
            if let Some(frame) = state.frames.get_mut(identifier) {
                frame.seed = seed;
                frame.captured_at_monotonic_nanoseconds = u64::from(seed);
            }
            Self::frame_callbacks(&state, identifier)
        };
        callbacks.iter().for_each(|callback| callback());
    }

    pub(super) fn emit(&self, frame: IosSimulatorFramebuffer) {
        let callbacks = {
            let mut state = self.state.lock().unwrap();
            let identifier = frame.descriptor.identifier.clone();
            state.frames.insert(identifier.clone(), frame);
            Self::frame_callbacks(&state, &identifier)
        };
        callbacks.iter().for_each(|callback| callback());
    }

    fn any_topology(state: &State) -> Option<FramebufferCallback> {
        state.callbacks.values().next().map(|callback| callback.topology.clone())
    }

    /// The displays stay described and stop answering.
    pub(super) fn lose_frames(&self) {
        self.state.lock().unwrap().frames.clear();
    }

    pub(super) fn replace_topology(&self, frames: &[IosSimulatorFramebuffer]) {
        let callback = {
            let mut state = self.state.lock().unwrap();
            state.descriptors = frames.iter().map(|frame| frame.descriptor.identifier.clone()).collect();
            state.frames = frames.iter().map(|frame| (frame.descriptor.identifier.clone(), frame.clone())).collect();
            Self::any_topology(&state)
        };
        if let Some(callback) = callback {
            callback();
        }
    }

    fn fail_descriptor_reads(&self, error: TrailError) {
        let callback = {
            let mut state = self.state.lock().unwrap();
            // A replaced framebuffer service also stops yielding surfaces for old descriptors.
            state.descriptor_error = Some(error);
            state.frames.clear();
            Self::any_topology(&state)
        };
        if let Some(callback) = callback {
            callback();
        }
    }
}

impl IosSimulatorFramebufferBackendConnection for FakeConnection {
    fn descriptors(&self) -> TrailResult<Vec<IosSimulatorFramebufferDescriptor>> {
        let mut state = self.state.lock().unwrap();
        state.descriptor_read_count += 1;
        if let Some(error) = &state.descriptor_error {
            return Err(error.clone());
        }
        Ok(state
            .descriptors
            .iter()
            .map(|identifier| IosSimulatorFramebufferDescriptor { identifier: identifier.clone() })
            .collect())
    }

    fn current_frame(&self, descriptor: &IosSimulatorFramebufferDescriptor) -> Option<IosSimulatorFramebuffer> {
        self.state.lock().unwrap().frames.get(&descriptor.identifier).cloned()
    }

    /// It remembers nothing.
    fn refresh(&self) {}

    fn register(
        &self,
        descriptor: &IosSimulatorFramebufferDescriptor,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<IosSimulatorFramebufferRegistration> {
        let mut state = self.state.lock().unwrap();
        state.register_count += 1;
        let identifier = state.register_count.to_string();
        state.callbacks.insert(
            identifier.clone(),
            Callback { identifier: descriptor.identifier.clone(), frame: frame_changed, topology: topology_changed },
        );
        Ok(IosSimulatorFramebufferRegistration { identifier })
    }

    fn unregister(&self, registration: &IosSimulatorFramebufferRegistration) {
        self.state.lock().unwrap().callbacks.remove(&registration.identifier);
    }

    fn close(&self) {
        let mut state = self.state.lock().unwrap();
        state.callbacks.clear();
        state.close_count += 1;
    }
}

struct FakeBackend(Arc<FakeConnection>);

impl IosSimulatorFramebufferBackend for FakeBackend {
    fn connect(&self, _: &str, _: &CallbackQueue) -> TrailResult<Arc<dyn IosSimulatorFramebufferBackendConnection>> {
        Ok(self.0.clone())
    }
}

fn source(connection: &Arc<FakeConnection>) -> (IosSimulatorFramebufferSource, CallbackQueue) {
    let queue = media_queue("framebuffer-test");
    let source = IosSimulatorFramebufferSource::with_backend(
        "fixture",
        queue.clone(),
        Arc::new(FakeBackend(connection.clone())),
    );
    (source, queue)
}

type Received = Arc<Mutex<Vec<IosSimulatorFramebuffer>>>;

fn start(source: &IosSimulatorFramebufferSource) -> Received {
    let received = Received::default();
    let into = received.clone();
    source.start(Arc::new(move |frame| into.lock().unwrap().push(frame)), Arc::new(|_| {})).expect("a started source");
    received
}

fn count(received: &Received) -> usize {
    received.lock().unwrap().len()
}

fn last(received: &Received) -> IosSimulatorFramebuffer {
    received.lock().unwrap().last().expect("a frame").clone()
}

fn same_surface(left: &IosSimulatorFramebuffer, right: &IosSimulatorFramebuffer) -> bool {
    std::ptr::eq(left.surface.raw(), right.surface.raw())
}

#[test]
fn the_largest_display_is_picked_and_a_topology_rewire_replaces_callbacks() {
    let connection = FakeConnection::new(&[frame("small", 100, 100, 1), frame("main", 200, 400, 1)]);
    let (source, queue) = source(&connection);
    let drain = || queue.exec_sync(|| {});
    let received = start(&source);
    drain();
    let identifiers: Vec<_> =
        received.lock().unwrap().iter().map(|frame| frame.descriptor.identifier.clone()).collect();
    assert_eq!(identifiers, ["main"]);
    assert_eq!(connection.active_registrations(), 2);

    // A frame callback is authoritative even when the live surface keeps its identity and seed.
    connection.emit_seed("main", 1);
    drain();
    assert_eq!(count(&received), 2);
    connection.emit_seed("main", 2);
    drain();
    assert_eq!(count(&received), 3);

    let replacement = frame("main", 200, 400, 2);
    connection.emit(replacement.clone());
    drain();
    assert_eq!(count(&received), 4);
    assert!(same_surface(&last(&received), &replacement));

    connection.emit_seed("main", 2);
    drain();
    assert_eq!(count(&received), 5);
    assert_eq!(connection.read_count(), 1);

    connection.replace_topology(&[frame("rotated", 400, 200, 3)]);
    drain();
    assert_eq!(last(&received).descriptor.identifier, "rotated");
    assert_eq!(connection.active_registrations(), 1);

    source.stop();
    source.stop();
    assert_eq!(connection.active_registrations(), 0);
    assert_eq!(connection.close_count(), 1);
}

#[test]
fn a_topology_callback_on_a_live_display_rereads_the_surface_without_registering_again() {
    let connection = FakeConnection::new(&[frame("main", 200, 400, 1)]);
    let (source, queue) = source(&connection);
    let received = start(&source);
    assert_eq!(connection.register_count(), 1);
    let swapped = frame("main", 400, 200, 2);
    connection.replace_topology(std::slice::from_ref(&swapped));
    queue.exec_sync(|| {});
    assert_eq!(connection.register_count(), 1);
    assert_eq!(connection.read_count(), 1);
    assert!(same_surface(&last(&received), &swapped));
    source.stop();
}

#[test]
fn the_visual_sampler_emits_an_exact_bounded_luma_tile() {
    let frame = frame_of("main", surface(64, 64, [0, 0, 255, 255]), 1, 1);
    let geometry = geometry(32.0, 32.0, 2.0, DevicePhysicalOrientation::Portrait);
    let sample = IosSimulatorVisualSampler::sample(&frame, geometry, ScreenStreamEpoch::new(1).unwrap(), 1).unwrap();
    assert_eq!(sample.luma.len(), 1_024);
    assert!(sample.luma.iter().all(|value| *value == sample.luma[0]));
    assert!(sample.luma[0] == 53 || sample.luma[0] == 54);
    assert_eq!(sample.geometry, geometry);
}

#[test]
fn a_backend_read_failure_ends_the_source_with_a_typed_error() {
    let connection = FakeConnection::new(&[frame("main", 200, 400, 1)]);
    let (source, queue) = source(&connection);
    let terminal = Arc::new(Mutex::new(None));
    let into = terminal.clone();
    source.start(Arc::new(|_| {}), Arc::new(move |error| *into.lock().unwrap() = Some(error))).unwrap();
    connection.fail_descriptor_reads(TrailError::new(TrailErrorCode::DeviceChanged, "Framebuffer service changed."));
    queue.exec_sync(|| {});
    assert_eq!(terminal.lock().unwrap().as_ref().map(|error| error.code), Some(TrailErrorCode::DeviceChanged));
    assert_eq!(connection.active_registrations(), 0);
    assert_eq!(connection.close_count(), 1);
}

#[test]
fn a_foldable_streams_only_its_lit_panel_and_reports_damage_on_the_other() {
    // iPhone Duo unfolded: the inner surface is already upright (2853×2007) while XCTest measures
    // the native buffer one pixel short and portrait (2006×2852).
    let connection = FakeConnection::new(&[frame("cover", 1398, 2034, 1), frame("inner", 2853, 2007, 1)]);
    let (source, queue) = source(&connection);
    let drain = || queue.exec_sync(|| {});
    let damage = Arc::new(Mutex::new(0));
    let counted = || {
        let damage = damage.clone();
        Some(Arc::new(move || *damage.lock().unwrap() += 1) as FramebufferCallback)
    };
    source.select(Some(pixel_size(1398, 2034)), counted());
    drain();
    let received = start(&source);
    // The larger inner panel is dark: it must not win the selection by area.
    assert_eq!(last(&received).descriptor.identifier, "cover");

    connection.emit_seed("inner", 2);
    drain();
    assert_eq!(*damage.lock().unwrap(), 1);
    assert_eq!(last(&received).descriptor.identifier, "cover");

    source.select(Some(pixel_size(2006, 2852)), counted());
    drain();
    assert_eq!(last(&received).descriptor.identifier, "inner");

    // Unbound (single-panel geometry): the largest framebuffer.
    source.select(None, None);
    drain();
    connection.emit_seed("cover", 3);
    drain();
    assert_eq!(last(&received).descriptor.identifier, "inner");
    assert_eq!(*damage.lock().unwrap(), 1);
    source.stop();
}

#[test]
fn panel_identity_tolerates_a_one_pixel_shortfall_in_either_orientation() {
    let upright = frame("inner", 2853, 2007, 1);
    let native = pixel_size(2006, 2852);
    assert!(IosSimulatorFramebufferSource::matches(&upright, native));
    assert!(!IosSimulatorFramebufferSource::matches(&upright, pixel_size(1398, 2034)));
    let twin = frame("twin", 2007, 2853, 1);
    // Two candidates of the selected shape are ambiguous: never guess a panel.
    assert!(IosSimulatorFramebufferSource::pick(&[upright.clone(), twin], Some(native)).is_none());
    assert_eq!(IosSimulatorFramebufferSource::pick(&[upright], Some(native)).map(|frame| frame.width), Some(2853));
}
