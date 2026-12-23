//! An immutable decoded image.

use std::sync::Arc;

use image::RgbaImage;
use tiny_skia::{Pixmap, PremultipliedColorU8};

use crate::geometry::CGRect;

#[derive(Clone)]
pub struct Picture(Arc<Pixmap>);

impl Picture {
    pub(super) fn from_pixmap(pixmap: Pixmap) -> Self {
        Self(Arc::new(pixmap))
    }

    pub(super) fn pixmap(&self) -> &Pixmap {
        &self.0
    }

    pub(super) fn sharing(pixels: Arc<Pixmap>) -> Self {
        Self(pixels)
    }

    pub(super) fn shared(&self) -> Arc<Pixmap> {
        self.0.clone()
    }

    /// A picture of opaque pixels: RGBA, rows top-down and back to back.
    pub fn from_opaque(width: usize, height: usize, rgba: Vec<u8>) -> Option<Self> {
        let size = tiny_skia::IntSize::from_wh(u32::try_from(width).ok()?, u32::try_from(height).ok()?)?;
        Pixmap::from_vec(rgba, size).map(Self::from_pixmap)
    }

    /// The premultiplied pixels: RGBA, rows top-down and back to back. Over black they are the
    /// colors as they are.
    pub fn pixels(&self) -> &[u8] {
        self.0.data()
    }

    pub fn width(&self) -> usize {
        self.0.width() as usize
    }

    pub fn height(&self) -> usize {
        self.0.height() as usize
    }

    /// Reads a PNG or a WebP, whichever the data is.
    pub fn decode(data: &[u8]) -> Option<Self> {
        Self::from_rgba(&image::load_from_memory(data).ok()?.into_rgba8())
    }

    pub fn png(&self) -> Option<Vec<u8>> {
        let mut data = std::io::Cursor::new(Vec::new());
        self.rgba()?.write_to(&mut data, image::ImageFormat::Png).ok()?;
        Some(data.into_inner())
    }

    /// The part inside `area`, in pixels from the top left.
    pub fn cropped(&self, area: CGRect) -> Option<Self> {
        let left = area.origin.x.floor().max(0.0) as usize;
        let top = area.origin.y.floor().max(0.0) as usize;
        let right = ((area.origin.x + area.size.width).ceil().max(0.0) as usize).min(self.width());
        let bottom = ((area.origin.y + area.size.height).ceil().max(0.0) as usize).min(self.height());
        let (width, height) = (right.checked_sub(left)?, bottom.checked_sub(top)?);
        let mut part = Pixmap::new(u32::try_from(width).ok()?, u32::try_from(height).ok()?)?;
        let row = self.width() * 4;
        for (line, target) in part.data_mut().chunks_exact_mut(width * 4).enumerate() {
            let at = (top + line) * row + left * 4;
            target.copy_from_slice(self.0.data().get(at..at + width * 4)?);
        }
        Some(Self::from_pixmap(part))
    }

    /// The pixels with straight alpha, top row first.
    pub fn rgba(&self) -> Option<RgbaImage> {
        let mut image = RgbaImage::new(self.0.width(), self.0.height());
        for (target, source) in image.pixels_mut().zip(self.0.pixels()) {
            let straight = source.demultiply();
            target.0 = [straight.red(), straight.green(), straight.blue(), straight.alpha()];
        }
        Some(image)
    }

    /// A picture of straight-alpha sRGB pixels.
    pub fn from_rgba(image: &RgbaImage) -> Option<Self> {
        let mut pixmap = Pixmap::new(image.width(), image.height())?;
        for (target, source) in pixmap.pixels_mut().iter_mut().zip(image.pixels()) {
            let [red, green, blue, alpha] = source.0;
            let times = |value: u8| ((u32::from(value) * u32::from(alpha) + 127) / 255) as u8;
            *target = PremultipliedColorU8::from_rgba(times(red), times(green), times(blue), alpha)?;
        }
        Some(Self::from_pixmap(pixmap))
    }
}
