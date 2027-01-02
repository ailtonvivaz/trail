//! What a framebuffer is and who provides it.

use std::sync::Arc;

use dispatch2::{DispatchQueue, DispatchRetained};
use trail_base::{TrailError, TrailResult};
use trail_runtime::ScreenPixelSize;

pub use crate::native::Surface;

/// The serial queue SimulatorKit's callbacks and the hub's media work run on.
pub type CallbackQueue = DispatchRetained<DispatchQueue>;

pub type FramebufferCallback = Arc<dyn Fn() + Send + Sync>;
pub type FramebufferHandler = Arc<dyn Fn(IosSimulatorFramebuffer) + Send + Sync>;
pub type FramebufferTerminalHandler = Arc<dyn Fn(TrailError) + Send + Sync>;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorFramebufferDescriptor {
    pub identifier: String,
}

/// The IOSurface is retained by this value and is only read synchronously by the hub's media
/// queue. SimulatorKit owns and mutates the storage, so consumers must copy before an
/// asynchronous encode.
#[derive(Debug, Clone)]
pub struct IosSimulatorFramebuffer {
    pub descriptor: IosSimulatorFramebufferDescriptor,
    pub surface: Surface,
    pub width: usize,
    pub height: usize,
    pub seed: u32,
    pub captured_at_monotonic_nanoseconds: u64,
}

impl IosSimulatorFramebuffer {
    pub fn area(&self) -> usize {
        self.width.saturating_mul(self.height)
    }

    pub(crate) fn pixel_size(&self) -> TrailResult<ScreenPixelSize> {
        ScreenPixelSize::new(self.width as i64, self.height as i64)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorFramebufferRegistration {
    pub identifier: String,
}

pub trait IosSimulatorFramebufferBackendConnection: Send + Sync {
    fn descriptors(&self) -> TrailResult<Vec<IosSimulatorFramebufferDescriptor>>;
    fn current_frame(&self, descriptor: &IosSimulatorFramebufferDescriptor) -> Option<IosSimulatorFramebuffer>;
    /// Makes the next `current_frame` of every display ask the Simulator, whatever it said before.
    fn refresh(&self);
    fn register(
        &self,
        descriptor: &IosSimulatorFramebufferDescriptor,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<IosSimulatorFramebufferRegistration>;
    fn unregister(&self, registration: &IosSimulatorFramebufferRegistration);
    fn close(&self);
}

pub trait IosSimulatorFramebufferBackend: Send + Sync {
    fn connect(
        &self,
        device_udid: &str,
        callback_queue: &CallbackQueue,
    ) -> TrailResult<Arc<dyn IosSimulatorFramebufferBackendConnection>>;
}

pub trait IosSimulatorFramebufferSourcing: Send + Sync {
    fn start(&self, on_frame: FramebufferHandler, on_terminal: FramebufferTerminalHandler) -> TrailResult<()>;

    /// Binds the source to the panel whose native buffer has `native_pixel_size` (a multi-panel
    /// device lights one panel at a time), or to the largest framebuffer when `None`. While bound,
    /// damage on any other panel reports `on_unselected_damage`: a dark panel draws nothing, so
    /// that damage means the lit panel may have changed.
    fn select(&self, native_pixel_size: Option<ScreenPixelSize>, on_unselected_damage: Option<FramebufferCallback>) {
        let _ = (native_pixel_size, on_unselected_damage);
    }

    /// While a panel is selected, hands over each frame another panel draws (a fold lights one
    /// panel while the other goes dark); `None` stops.
    fn observe_unselected_frames(&self, handler: Option<FramebufferHandler>) {
        let _ = handler;
    }

    fn request_current_frame(&self);
    fn stop(&self);
}
