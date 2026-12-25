//! What `native` is on the Mac, drawn on the processor: the same interface, so every rule about a
//! frame, a touch or a caption is written once. Pixels are premultiplied sRGB, y up like Core
//! Graphics.

mod bitmap;
mod frame_canvas;
mod layer;
mod picture;
mod text;
mod upright;

pub use bitmap::{Bitmap, Color};
pub(crate) use bitmap::{Blend, Path};
pub(crate) use frame_canvas::Shell;
pub use frame_canvas::{FrameCanvas, PixelArea};
pub(crate) use layer::Layer;
pub use picture::Picture;
pub(crate) use text::{Font, Line, Typesetter, line_break_ends};

/// The Mac drains an autorelease pool around its drawing; there is none here.
pub(crate) fn pooled<T>(work: impl FnOnce() -> T) -> T {
    work()
}
