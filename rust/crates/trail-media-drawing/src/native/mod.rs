//! CoreGraphics, Core Image, Core Text, Core Video and ImageIO behind a safe interface.
#![allow(unsafe_code)]

mod bitmap;
mod core_image;
mod picture;
mod pixel_buffer;
mod text;

pub use bitmap::{Bitmap, Color};
pub(crate) use bitmap::{Blend, Path};
pub(crate) use core_image::Layer;
pub use picture::Picture;
#[cfg(test)]
pub(crate) use pixel_buffer::test_support;
pub(crate) use pixel_buffer::with_bgra_bitmap;
pub(crate) use text::{Font, Line, Typesetter, line_break_ends};
pub(crate) use trail_ios_toolchain::native::pooled;

use objc2_core_foundation::CFRetained;
use objc2_core_graphics::{CGColorSpace, kCGColorSpaceSRGB};

fn srgb_space() -> Option<CFRetained<CGColorSpace>> {
    // SAFETY: a constant CoreGraphics exports for the life of the process.
    CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB }))
}
