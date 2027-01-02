use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenPixelSize;

use super::framebuffer::*;
use super::simulator_kit_backend::SimulatorKitFramebufferBackend;

/// A booted Simulator always has a display port; none means the guest booted without its display
/// (see `IosSimulatorFramebufferDisplayProbe`).
pub(super) fn display_unavailable() -> TrailError {
    TrailError::new(
        TrailErrorCode::DeviceNotReady,
        "The iOS Simulator has no framebuffer display; it must be restarted.",
    )
    .retryable(true)
    .detail("cause", "display_unavailable")
}

#[derive(Default)]
struct State {
    connection: Option<Arc<dyn IosSimulatorFramebufferBackendConnection>>,
    registrations: Vec<IosSimulatorFramebufferRegistration>,
    descriptors: Vec<IosSimulatorFramebufferDescriptor>,
    on_frame: Option<FramebufferHandler>,
    on_terminal: Option<FramebufferTerminalHandler>,
    selected_native_size: Option<ScreenPixelSize>,
    on_unselected_damage: Option<FramebufferCallback>,
    on_unselected_frame: Option<FramebufferHandler>,
    active: bool,
}

struct Inner {
    device_udid: String,
    callback_queue: CallbackQueue,
    backend: Arc<dyn IosSimulatorFramebufferBackend>,
    state: Mutex<State>,
}

pub struct IosSimulatorFramebufferSource {
    inner: Arc<Inner>,
}

impl IosSimulatorFramebufferSource {
    /// XCTest measures a panel one pixel short of its framebuffer on some panels (iPhone Duo's
    /// inner panel: 2006x2852 vs 2007x2853); identity is by shape within this tolerance.
    pub const PANEL_SIZE_TOLERANCE: i64 = 2;
    /// Smallest framebuffer treated as a panel (iPhone Duo's cover is 1398x2034; the TV-out
    /// overlay is 720x480).
    pub const MINIMUM_PANEL_AREA: usize = 1_000_000;

    pub fn new(device_udid: impl Into<String>, callback_queue: CallbackQueue) -> Self {
        Self::with_backend(device_udid, callback_queue, Arc::new(SimulatorKitFramebufferBackend::default()))
    }

    pub fn with_backend(
        device_udid: impl Into<String>,
        callback_queue: CallbackQueue,
        backend: Arc<dyn IosSimulatorFramebufferBackend>,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                device_udid: device_udid.into(),
                callback_queue,
                backend,
                state: Mutex::new(State::default()),
            }),
        }
    }

    /// A panel is identified by its shape in either orientation: the guest may lay a panel's
    /// framebuffer out upright (iPhone Duo's inner panel is 2853x2007 while unfolded) even though
    /// XCTest reports its native buffer portrait.
    pub fn matches(frame: &IosSimulatorFramebuffer, size: ScreenPixelSize) -> bool {
        let close = |a: usize, b: i64| (a as i64 - b).abs() <= Self::PANEL_SIZE_TOLERANCE;
        (close(frame.width, size.width) && close(frame.height, size.height))
            || (close(frame.width, size.height) && close(frame.height, size.width))
    }

    /// The selected panel's frame, or the largest framebuffer when no panel is selected.
    pub fn pick(
        frames: &[IosSimulatorFramebuffer],
        selected: Option<ScreenPixelSize>,
    ) -> Option<IosSimulatorFramebuffer> {
        if let Some(selected) = selected {
            let mut matching = frames.iter().filter(|frame| Self::matches(frame, selected));
            let first = matching.next()?;
            return matching.next().is_none().then(|| first.clone());
        }
        // SimulatorKit exposes the primary display first. Preserve that order for equal-area
        // planes instead of sorting private-object identities and accidentally selecting an idle
        // full-size overlay.
        let mut best: Option<&IosSimulatorFramebuffer> = None;
        for frame in frames {
            if best.is_none_or(|current| frame.area() > current.area()) {
                best = Some(frame);
            }
        }
        best.cloned()
    }
}

impl IosSimulatorFramebufferSourcing for IosSimulatorFramebufferSource {
    fn start(&self, on_frame: FramebufferHandler, on_terminal: FramebufferTerminalHandler) -> TrailResult<()> {
        let inner = &self.inner;
        let connection = inner.backend.connect(&inner.device_udid, &inner.callback_queue)?;
        {
            let mut state = inner.lock();
            if state.active {
                drop(state);
                connection.close();
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "The iOS Simulator framebuffer source is already active.",
                ));
            }
            state.active = true;
            state.connection = Some(connection);
            state.on_frame = Some(on_frame);
            state.on_terminal = Some(on_terminal);
        }
        Inner::rewire(inner).inspect_err(|_| inner.stop())
    }

    fn select(&self, native_pixel_size: Option<ScreenPixelSize>, on_unselected_damage: Option<FramebufferCallback>) {
        {
            let mut state = self.inner.lock();
            state.selected_native_size = native_pixel_size;
            state.on_unselected_damage = native_pixel_size.and(on_unselected_damage);
        }
        self.request_current_frame();
    }

    fn observe_unselected_frames(&self, handler: Option<FramebufferHandler>) {
        self.inner.lock().on_unselected_frame = handler;
    }

    fn request_current_frame(&self) {
        let weak = Arc::downgrade(&self.inner);
        self.inner.callback_queue.exec_async(move || {
            if let Some(inner) = weak.upgrade() {
                inner.refresh();
                inner.emit_current();
            }
        });
    }

    fn stop(&self) {
        self.inner.stop();
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update replaces whole fields.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn stop(&self) {
        let (connection, registrations) = {
            let mut state = self.lock();
            if !state.active {
                return;
            }
            state.active = false;
            state.descriptors.clear();
            state.on_frame = None;
            state.on_terminal = None;
            state.on_unselected_damage = None;
            state.on_unselected_frame = None;
            (state.connection.take(), std::mem::take(&mut state.registrations))
        };
        let Some(connection) = connection else { return };
        for registration in &registrations {
            connection.unregister(registration);
        }
        connection.close();
    }

    fn rewire(inner: &Arc<Self>) -> TrailResult<()> {
        let (connection, old) = {
            let mut state = inner.lock();
            let Some(connection) = state.connection.clone().filter(|_| state.active) else {
                return Err(TrailError::new(TrailErrorCode::Cancelled, "Framebuffer source is stopped."));
            };
            state.descriptors.clear();
            (connection, std::mem::take(&mut state.registrations))
        };
        for registration in &old {
            connection.unregister(registration);
        }

        let descriptors = connection.descriptors()?;
        if descriptors.is_empty() {
            return Err(display_unavailable());
        }
        let mut registrations = Vec::with_capacity(descriptors.len());
        for descriptor in &descriptors {
            // The callback itself is SimulatorKit's authoritative content-change signal. A live
            // surface can mutate without changing either its IOSurface ID or seed.
            let damage: Weak<Self> = Arc::downgrade(inner);
            let damaged = descriptor.clone();
            let topology: Weak<Self> = Arc::downgrade(inner);
            let registered = connection.register(
                descriptor,
                Arc::new(move || {
                    if let Some(inner) = damage.upgrade() {
                        inner.handle_damage(&damaged);
                    }
                }),
                Arc::new(move || {
                    if let Some(inner) = topology.upgrade() {
                        Inner::handle_topology_change(&inner);
                    }
                }),
            );
            match registered {
                Ok(registration) => registrations.push(registration),
                Err(error) => {
                    for registration in &registrations {
                        connection.unregister(registration);
                    }
                    return Err(error);
                }
            }
        }
        {
            let mut state = inner.lock();
            if state.active && state.connection.is_some() {
                state.registrations = registrations;
                state.descriptors = descriptors;
            } else {
                drop(state);
                for registration in &registrations {
                    connection.unregister(registration);
                }
                return Ok(());
            }
        }
        if !inner.emit_current() {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The iOS Simulator framebuffer surface is unavailable after callback registration.",
            )
            .retryable(true));
        }
        Ok(())
    }

    /// SimulatorKit fires surfaces/properties callbacks for surface swaps (rotation, scale) on the
    /// same display, and also in response to our own `updateIOPorts`/registration. Re-reading the
    /// live registration's current surface covers the swap; re-registering on every callback fed
    /// itself and pinned both callback queues at ~100% CPU each (Xcode 27.2). Only a display whose
    /// descriptor no longer yields a surface is rewired.
    fn handle_topology_change(inner: &Arc<Self>) {
        if inner.emit_current() {
            return;
        }
        if let Err(error) = Self::rewire(inner) {
            inner.terminate(error);
        }
    }

    fn handle_damage(&self, descriptor: &IosSimulatorFramebufferDescriptor) {
        let (connection, selected, on_damage, on_frame) = {
            let state = self.lock();
            if state.active {
                (
                    state.connection.clone(),
                    state.selected_native_size,
                    state.on_unselected_damage.clone(),
                    state.on_unselected_frame.clone(),
                )
            } else {
                (None, None, None, None)
            }
        };
        if let (Some(connection), Some(selected)) = (connection, selected)
            && let Some(frame) = connection.current_frame(descriptor)
            && frame.width > 0
            && frame.height > 0
            && !IosSimulatorFramebufferSource::matches(&frame, selected)
        {
            if let Some(on_damage) = on_damage {
                on_damage();
            }
            // Only the other integrated panel: an idle overlay (TV out) is never a panel.
            if frame.area() >= IosSimulatorFramebufferSource::MINIMUM_PANEL_AREA
                && let Some(on_frame) = on_frame
            {
                on_frame(frame);
            }
        }
        self.emit_current();
    }

    /// Callbacks keep what is known about the displays up to date. Whoever asks for the screen may
    /// be asking because they stopped.
    fn refresh(&self) {
        let connection = self.lock().connection.clone();
        if let Some(connection) = connection {
            connection.refresh();
        }
    }

    fn emit_current(&self) -> bool {
        let (connection, descriptors, selected, on_damage) = {
            let state = self.lock();
            if !state.active {
                return false;
            }
            (
                state.connection.clone(),
                state.descriptors.clone(),
                state.selected_native_size,
                state.on_unselected_damage.clone(),
            )
        };
        let Some(connection) = connection else { return false };
        let frames: Vec<_> = descriptors.iter().filter_map(|descriptor| connection.current_frame(descriptor)).collect();
        let Some(best) = IosSimulatorFramebufferSource::pick(&frames, selected) else {
            // The bound panel is gone (topology changed) or ambiguous: ask for re-resolution
            // instead of streaming another panel.
            if let Some(on_damage) = on_damage {
                on_damage();
            }
            return false;
        };
        if best.width == 0 || best.height == 0 {
            return false;
        }
        let callback = {
            let state = self.lock();
            state.on_frame.clone().filter(|_| state.active)
        };
        if let Some(callback) = callback {
            callback(best);
        }
        true
    }

    fn terminate(&self, error: TrailError) {
        let callback = {
            let state = self.lock();
            state.on_terminal.clone().filter(|_| state.active)
        };
        if let Some(callback) = callback {
            self.stop();
            callback(error);
        }
    }
}
