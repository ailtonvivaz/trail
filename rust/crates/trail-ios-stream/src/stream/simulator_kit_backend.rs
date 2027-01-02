//! The framebuffers of a booted Simulator, read in process through CoreSimulator and SimulatorKit.

use std::any::Any;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_stream::ScreenStreamProducerMetricsRecorder;

use super::framebuffer::*;
use crate::native::LiveSimulatorKitRuntime;

/// An object the runtime hands out; only the runtime that made it knows what it is.
pub type RuntimeObject = Arc<dyn Any + Send + Sync>;
/// A registration's callbacks, alive for as long as the registration.
pub type RuntimeRegistration = Box<dyn Any + Send + Sync>;

/// The boundary around private framework loading and selector dispatch.
pub trait SimulatorKitFramebufferRuntime: Send + Sync {
    /// The developer directory the service context is created with.
    fn load_frameworks(&self) -> TrailResult<String>;
    fn resolve_device(&self, udid: &str, developer_directory: &str) -> TrailResult<Option<RuntimeObject>>;
    fn device_state(&self, device: &RuntimeObject) -> TrailResult<String>;
    fn io_client(&self, device: &RuntimeObject) -> TrailResult<RuntimeObject>;
    fn framebuffer_descriptors(&self, io_client: &RuntimeObject) -> TrailResult<Vec<RuntimeObject>>;
    /// Stable for as long as the object lives.
    fn identifier(&self, descriptor: &RuntimeObject) -> String;
    fn framebuffer_surface(&self, descriptor: &RuntimeObject) -> TrailResult<Option<Surface>>;
    fn register_callbacks(
        &self,
        descriptor: &RuntimeObject,
        callback_queue: &CallbackQueue,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<RuntimeRegistration>;
    fn unregister_callbacks(&self, descriptor: &RuntimeObject, registration: &RuntimeRegistration) -> TrailResult<()>;
}

#[derive(Clone)]
pub struct SimulatorKitFramebufferBackend {
    clock: SharedClock,
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    runtime: Arc<dyn SimulatorKitFramebufferRuntime>,
}

impl Default for SimulatorKitFramebufferBackend {
    fn default() -> Self {
        Self::new(ContinuousRuntimeClock::shared(), Arc::default())
    }
}

impl SimulatorKitFramebufferBackend {
    pub fn new(clock: SharedClock, metrics: Arc<ScreenStreamProducerMetricsRecorder>) -> Self {
        Self::with_runtime(clock, metrics, Arc::new(LiveSimulatorKitRuntime::default()))
    }

    pub fn with_runtime(
        clock: SharedClock,
        metrics: Arc<ScreenStreamProducerMetricsRecorder>,
        runtime: Arc<dyn SimulatorKitFramebufferRuntime>,
    ) -> Self {
        Self { clock, metrics, runtime }
    }
}

impl IosSimulatorFramebufferBackend for SimulatorKitFramebufferBackend {
    fn connect(
        &self,
        device_udid: &str,
        callback_queue: &CallbackQueue,
    ) -> TrailResult<Arc<dyn IosSimulatorFramebufferBackendConnection>> {
        let developer_directory = self.runtime.load_frameworks()?;
        let Some(device) = self.runtime.resolve_device(device_udid, &developer_directory)? else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "The booted iOS Simulator could not be resolved through CoreSimulator.",
            ));
        };
        if self.runtime.device_state(&device)? != "Booted" {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator framebuffer requires an already booted device.",
            )
            .retryable(true));
        }
        let io_client = self.runtime.io_client(&device)?;
        self.metrics.set_active_source(true);
        self.metrics.set_registered_framebuffer_callback_count(0);
        Ok(Arc::new(Connection {
            io_client,
            callback_queue: callback_queue.clone(),
            clock: self.clock.clone(),
            metrics: self.metrics.clone(),
            runtime: self.runtime.clone(),
            frame_callbacks: Arc::new(LatestCallbackCoalescer::new(callback_queue.clone())),
            topology_callbacks: Arc::new(LatestCallbackCoalescer::new(callback_queue.clone())),
            state: Arc::default(),
        }))
    }
}

#[derive(Default)]
struct CoalescerState {
    delivery_scheduled: bool,
    dirty: bool,
    latest: Option<FramebufferCallback>,
}

/// SimulatorKit may invoke its block synchronously or on a foreign queue. Every delivery crosses
/// the queue boundary, with at most one queued or running; events received while it is pending
/// collapse into one latest callback scheduled at the tail afterwards.
struct LatestCallbackCoalescer {
    queue: CallbackQueue,
    state: Mutex<CoalescerState>,
}

impl LatestCallbackCoalescer {
    fn new(queue: CallbackQueue) -> Self {
        Self { queue, state: Mutex::default() }
    }

    fn lock(&self) -> MutexGuard<'_, CoalescerState> {
        // Every update replaces whole fields.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn submit(self: &Arc<Self>, callback: FramebufferCallback) {
        {
            let mut state = self.lock();
            state.latest = Some(callback);
            if state.delivery_scheduled {
                state.dirty = true;
                return;
            }
            state.delivery_scheduled = true;
        }
        self.enqueue();
    }

    fn enqueue(self: &Arc<Self>) {
        let this = self.clone();
        self.queue.exec_async(move || this.deliver_once());
    }

    fn deliver_once(self: &Arc<Self>) {
        let callback = {
            let mut state = self.lock();
            state.dirty = false;
            state.latest.clone()
        };
        if let Some(callback) = callback {
            callback();
        }
        let again = {
            let mut state = self.lock();
            if state.dirty {
                state.dirty = false;
                true
            } else {
                state.delivery_scheduled = false;
                state.latest = None;
                false
            }
        };
        if again {
            self.enqueue();
        }
    }
}

struct Registered {
    /// The descriptor's identifier.
    display: String,
    descriptor: RuntimeObject,
    callbacks: RuntimeRegistration,
}

#[derive(Default)]
struct ConnectionState {
    objects: HashMap<String, RuntimeObject>,
    registrations: HashMap<String, Registered>,
    surfaces: KnownSurfaces,
    next_registration: u64,
    closed: bool,
}

/// What each registered display draws into, by descriptor: a surface, or nothing for a port that is
/// not in use (a Simulator has several).
///
/// Asking SimulatorKit is a round trip to another process, for every display and every frame if
/// nothing remembers the answers. An answer is good until a surfaces or properties callback says
/// otherwise, a frame does not fit it, or somebody wants the screen without waiting for either.
#[derive(Default)]
struct KnownSurfaces {
    surfaces: HashMap<String, Option<KnownSurface>>,
    /// Moves every time an answer is dropped: one that was on its way then is not kept.
    generation: u64,
}

struct KnownSurface {
    surface: Surface,
    /// The surface's seed when it was read, and then at each frame of its display.
    seed: u32,
}

impl KnownSurfaces {
    fn forget(&mut self) {
        self.surfaces.clear();
        self.generation += 1;
    }

    /// The display drew a frame, so it has a surface and that surface changed. An answer that does
    /// not fit is dropped: nothing, or a surface that stayed the same because another took its place.
    fn drew(&mut self, display: &str) {
        if let Some(Some(known)) = self.surfaces.get_mut(display) {
            let seed = known.surface.seed();
            if std::mem::replace(&mut known.seed, seed) != seed {
                return;
            }
        }
        self.surfaces.remove(display);
        self.generation += 1;
    }
}

fn lock(state: &Mutex<ConnectionState>) -> MutexGuard<'_, ConnectionState> {
    // Every update leaves the maps consistent.
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Connection {
    io_client: RuntimeObject,
    callback_queue: CallbackQueue,
    clock: SharedClock,
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    runtime: Arc<dyn SimulatorKitFramebufferRuntime>,
    frame_callbacks: Arc<LatestCallbackCoalescer>,
    topology_callbacks: Arc<LatestCallbackCoalescer>,
    state: Arc<Mutex<ConnectionState>>,
}

impl Connection {
    fn lock(&self) -> MutexGuard<'_, ConnectionState> {
        lock(&self.state)
    }

    /// The surface the display draws into now.
    fn surface(&self, display: &str) -> Option<Surface> {
        let (object, generation) = {
            let state = self.lock();
            if state.closed {
                return None;
            }
            if let Some(known) = state.surfaces.surfaces.get(display) {
                return known.as_ref().map(|known| known.surface.clone());
            }
            (state.objects.get(display)?.clone(), state.surfaces.generation)
        };
        let surface = match self.runtime.framebuffer_surface(&object) {
            Ok(surface) => surface,
            Err(error) => {
                LOG.debug(
                    "Could not read the current SimulatorKit framebuffer surface",
                    &[("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let mut state = self.lock();
        // Nothing tells when the surface of a display without callbacks changes.
        let registered = state.registrations.values().any(|registered| registered.display == display);
        if registered && !state.closed && state.surfaces.generation == generation {
            let known = surface.clone().map(|surface| KnownSurface { seed: surface.seed(), surface });
            state.surfaces.surfaces.insert(display.to_owned(), known);
        }
        surface
    }

    fn unregister_runtime(&self, registered: &Registered, message: &'static str) {
        if let Err(error) = self.runtime.unregister_callbacks(&registered.descriptor, &registered.callbacks) {
            LOG.debug(message, &[("cause", LogValue::error(&error))]);
        }
    }
}

fn closed_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Framebuffer backend is closed.")
}

impl IosSimulatorFramebufferBackendConnection for Connection {
    fn descriptors(&self) -> TrailResult<Vec<IosSimulatorFramebufferDescriptor>> {
        if self.lock().closed {
            return Err(closed_error());
        }
        let mut next = HashMap::new();
        let mut order = Vec::new();
        for object in self.runtime.framebuffer_descriptors(&self.io_client)? {
            let identifier = self.runtime.identifier(&object);
            if !next.contains_key(&identifier) {
                order.push(IosSimulatorFramebufferDescriptor { identifier: identifier.clone() });
            }
            next.insert(identifier, object);
        }
        let mut state = self.lock();
        if state.closed {
            return Err(closed_error());
        }
        state.objects = next;
        state.surfaces.forget();
        Ok(order)
    }

    fn current_frame(&self, descriptor: &IosSimulatorFramebufferDescriptor) -> Option<IosSimulatorFramebuffer> {
        let surface = self.surface(&descriptor.identifier)?;
        let (width, height) = (surface.width(), surface.height());
        if width == 0 || height == 0 {
            return None;
        }
        let seed = surface.seed();
        Some(IosSimulatorFramebuffer {
            descriptor: descriptor.clone(),
            surface,
            width,
            height,
            seed,
            captured_at_monotonic_nanoseconds: self.clock.now(),
        })
    }

    fn refresh(&self) {
        self.lock().surfaces.forget();
    }

    fn register(
        &self,
        descriptor: &IosSimulatorFramebufferDescriptor,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<IosSimulatorFramebufferRegistration> {
        let changed_error = |message: &str| TrailError::new(TrailErrorCode::DeviceChanged, message.to_owned());
        let object = {
            let state = self.lock();
            match state.objects.get(&descriptor.identifier) {
                Some(object) if !state.closed => object.clone(),
                _ => return Err(changed_error("Framebuffer descriptor changed.")),
            }
        };
        let frames = self.frame_callbacks.clone();
        let topology = self.topology_callbacks.clone();
        let (drawing, changing) = (Arc::downgrade(&self.state), Arc::downgrade(&self.state));
        let display = descriptor.identifier.clone();
        // The answers are dropped at once, not in the queue: a frame already waiting there asks again.
        let callbacks = self.runtime.register_callbacks(
            &object,
            &self.callback_queue,
            Arc::new(move || {
                if let Some(state) = drawing.upgrade() {
                    lock(&state).surfaces.drew(&display);
                }
                frames.submit(frame_changed.clone());
            }),
            Arc::new(move || {
                if let Some(state) = changing.upgrade() {
                    lock(&state).surfaces.forget();
                }
                topology.submit(topology_changed.clone());
            }),
        )?;
        let registered = Registered { display: descriptor.identifier.clone(), descriptor: object, callbacks };

        let mut state = self.lock();
        // The identifier is the object's identity, so a surviving entry is the same object.
        if state.closed || !state.objects.contains_key(&descriptor.identifier) {
            let was_closed = state.closed;
            drop(state);
            self.unregister_runtime(&registered, "Could not unregister a stale SimulatorKit framebuffer callback");
            return Err(if was_closed {
                closed_error()
            } else {
                changed_error("Framebuffer descriptor changed during callback registration.").retryable(true)
            });
        }
        state.next_registration += 1;
        let identifier = state.next_registration.to_string();
        state.registrations.insert(identifier.clone(), registered);
        let count = state.registrations.len();
        drop(state);
        self.metrics.set_registered_framebuffer_callback_count(count);
        Ok(IosSimulatorFramebufferRegistration { identifier })
    }

    fn unregister(&self, registration: &IosSimulatorFramebufferRegistration) {
        let (registered, count) = {
            let mut state = self.lock();
            state.surfaces.forget();
            (state.registrations.remove(&registration.identifier), state.registrations.len())
        };
        let Some(registered) = registered else { return };
        self.metrics.set_registered_framebuffer_callback_count(count);
        self.unregister_runtime(&registered, "Could not unregister a SimulatorKit framebuffer callback");
    }

    fn close(&self) {
        let registrations = {
            let mut state = self.lock();
            if state.closed {
                return;
            }
            state.closed = true;
            state.objects.clear();
            state.surfaces.forget();
            std::mem::take(&mut state.registrations)
        };
        self.metrics.set_registered_framebuffer_callback_count(0);
        self.metrics.set_active_source(false);
        for registered in registrations.values() {
            self.unregister_runtime(
                registered,
                "Could not unregister a SimulatorKit framebuffer callback while closing",
            );
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        IosSimulatorFramebufferBackendConnection::close(self);
    }
}
