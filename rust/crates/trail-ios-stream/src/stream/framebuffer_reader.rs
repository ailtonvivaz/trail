//! The framebuffer on screen, read when somebody asks for it.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenPixelSize;

use super::framebuffer::*;
use super::framebuffer_source::{IosSimulatorFramebufferSource, display_unavailable};
use super::simulator_kit_backend::SimulatorKitFramebufferBackend;

/// The current frame of a display, without following it.
pub trait IosSimulatorFramebufferReading: Send + Sync {
    /// The frame on the panel whose native buffer has `native_pixel_size` (a multi-panel device
    /// lights one panel at a time), or on the largest display when `None`. The first read connects.
    fn read(&self, native_pixel_size: Option<ScreenPixelSize>) -> TrailResult<IosSimulatorFramebuffer>;
    /// Ends the connection; a later read opens another.
    fn close(&self);
}

struct Display {
    connection: Arc<dyn IosSimulatorFramebufferBackendConnection>,
    descriptors: Vec<IosSimulatorFramebufferDescriptor>,
}

impl Display {
    fn frames(&self) -> Vec<IosSimulatorFramebuffer> {
        self.descriptors.iter().filter_map(|descriptor| self.connection.current_frame(descriptor)).collect()
    }
}

impl Drop for Display {
    fn drop(&mut self) {
        self.connection.close();
    }
}

#[derive(Default)]
struct State {
    display: Option<Display>,
    /// A panel was read before, so an overlay that answers alone is not the screen.
    has_panel: bool,
}

fn is_panel(frame: &IosSimulatorFramebuffer) -> bool {
    frame.area() >= IosSimulatorFramebufferSource::MINIMUM_PANEL_AREA
}

/// Keeps one connection and registers nothing on it. SimulatorKit sends whoever registers a
/// message for every frame, and the guest draws into the surface whether or not anybody does.
pub struct IosSimulatorFramebufferReader {
    device_udid: String,
    callback_queue: CallbackQueue,
    backend: Arc<dyn IosSimulatorFramebufferBackend>,
    state: Mutex<State>,
}

impl IosSimulatorFramebufferReader {
    pub fn new(device_udid: impl Into<String>, callback_queue: CallbackQueue) -> Self {
        Self::with_backend(device_udid, callback_queue, Arc::new(SimulatorKitFramebufferBackend::default()))
    }

    pub fn with_backend(
        device_udid: impl Into<String>,
        callback_queue: CallbackQueue,
        backend: Arc<dyn IosSimulatorFramebufferBackend>,
    ) -> Self {
        Self { device_udid: device_udid.into(), callback_queue, backend, state: Mutex::default() }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update replaces whole fields.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn connect(&self) -> TrailResult<Display> {
        let connection = self.backend.connect(&self.device_udid, &self.callback_queue)?;
        let mut display = Display { connection, descriptors: Vec::new() };
        display.descriptors = described(&display.connection)?;
        Ok(display)
    }
}

fn described(
    connection: &Arc<dyn IosSimulatorFramebufferBackendConnection>,
) -> TrailResult<Vec<IosSimulatorFramebufferDescriptor>> {
    let descriptors = connection.descriptors()?;
    if descriptors.is_empty() { Err(display_unavailable()) } else { Ok(descriptors) }
}

impl IosSimulatorFramebufferReading for IosSimulatorFramebufferReader {
    fn read(&self, native_pixel_size: Option<ScreenPixelSize>) -> TrailResult<IosSimulatorFramebuffer> {
        let mut state = self.lock();
        // Put back only when it can still give the screen: a read that fails starts over.
        let mut display = match state.display.take() {
            Some(display) => display,
            None => self.connect()?,
        };
        let mut frames = display.frames();
        let mut picked = IosSimulatorFramebufferSource::pick(&frames, native_pixel_size);
        if !picked.as_ref().is_some_and(is_panel) {
            // The displays may have changed since they were described: an overlay that still answers
            // is not the screen.
            display.descriptors = described(&display.connection)?;
            frames = display.frames();
            picked = IosSimulatorFramebufferSource::pick(&frames, native_pixel_size);
        }
        let has_panel = frames.iter().any(is_panel);
        if frames.is_empty() || (state.has_panel && !has_panel) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The iOS Simulator framebuffer is temporarily unavailable.",
            )
            .retryable(true));
        }
        *state = State { display: Some(display), has_panel };
        picked.ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceChanged, "The iOS Simulator lit panel changed during the screenshot.")
                .retryable(true)
        })
    }

    fn close(&self) {
        drop(self.lock().display.take());
    }
}
