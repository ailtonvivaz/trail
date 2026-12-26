//! Looking at and acting on a device's screen: input, screen, perception, synchronization, the
//! small session models and what every device connection does. Platform neutral.

#![forbid(unsafe_code)]

mod application_context;
mod input;
mod perception;
mod screen;
mod session;
mod stream;
mod synchronization;
pub mod text;
mod video_timing;
mod wire;

pub use application_context::*;
pub use input::*;
pub use perception::*;
pub use screen::*;
pub use session::*;
pub use stream::*;
pub use synchronization::*;
pub use text::{has_text, is_blank_scalar, is_control_scalar, non_blank, trimmed};
pub use video_timing::*;

pub use trail_base::{DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform};
