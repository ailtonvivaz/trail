//! An immutable decoded image.

use image::RgbaImage;
use objc2_core_foundation::{CFData, CFMutableData, CFRetained, CFString, CGPoint, CGRect, CGSize};
use objc2_core_graphics::CGImage;
use objc2_image_io::{CGImageDestination, CGImageSource};

use super::bitmap::Bitmap;

/// A `CGImage`.
#[derive(Clone)]
pub struct Picture(CFRetained<CGImage>);

// SAFETY: a `CGImage` is immutable, and its retain count is atomic.
unsafe impl Send for Picture {}
// SAFETY: as above; every access reads.
unsafe impl Sync for Picture {}

impl Picture {
    pub fn from_cg(image: CFRetained<CGImage>) -> Self {
        Self(image)
    }

    pub fn cg(&self) -> &CGImage {
        &self.0
    }

    pub fn width(&self) -> usize {
        CGImage::width(Some(&self.0))
    }

    pub fn height(&self) -> usize {
        CGImage::height(Some(&self.0))
    }

    /// Reads any format ImageIO reads.
    pub fn decode(data: &[u8]) -> Option<Self> {
        let data = CFData::from_bytes(data);
        // SAFETY: no options dictionary is passed, and `data` outlives the call.
        let source = unsafe { CGImageSource::with_data(&data, None) }?;
        // SAFETY: no options dictionary is passed.
        unsafe { source.image_at_index(0, None) }.map(Self)
    }

    pub fn png(&self) -> Option<Vec<u8>> {
        let data = CFMutableData::new(None, 0)?;
        let kind = CFString::from_static_str("public.png");
        // SAFETY: no options dictionary is passed, and `data` is a mutable data of our own.
        let destination = unsafe { CGImageDestination::with_data(&data, &kind, 1, None) }?;
        // SAFETY: no properties dictionary is passed.
        unsafe { destination.add_image(&self.0, None) };
        // SAFETY: the destination has the one image it was made for.
        if !unsafe { destination.finalize() } {
            return None;
        }
        Some(data.to_vec())
    }

    /// The part inside `area`, in pixels from the top left.
    pub fn cropped(&self, area: CGRect) -> Option<Self> {
        CGImage::with_image_in_rect(Some(&self.0), area).map(Self)
    }

    fn bounds(&self) -> CGRect {
        CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize { width: self.width() as f64, height: self.height() as f64 },
        }
    }

    /// The pixels with straight alpha, top row first.
    pub fn rgba(&self) -> Option<RgbaImage> {
        let (width, height) = (self.width(), self.height());
        let mut bitmap = Bitmap::rgba(width, height)?;
        bitmap.draw(self, self.bounds());
        let (bytes, row) = bitmap.bytes_mut()?;
        let mut image = RgbaImage::new(u32::try_from(width).ok()?, u32::try_from(height).ok()?);
        for (x, y, pixel) in image.enumerate_pixels_mut() {
            let at = y as usize * row + x as usize * 4;
            let [red, green, blue, alpha] = <[u8; 4]>::try_from(bytes.get(at..at + 4)?).ok()?;
            let straight = |value: u8| {
                if alpha == 0 {
                    0
                } else {
                    ((u32::from(value) * 255 + u32::from(alpha) / 2) / u32::from(alpha)).min(255) as u8
                }
            };
            pixel.0 = [straight(red), straight(green), straight(blue), alpha];
        }
        Some(image)
    }

    /// A picture of straight-alpha sRGB pixels.
    pub fn from_rgba(image: &RgbaImage) -> Option<Self> {
        let mut bitmap = Bitmap::rgba(image.width() as usize, image.height() as usize)?;
        let (bytes, row) = bitmap.bytes_mut()?;
        for (x, y, pixel) in image.enumerate_pixels() {
            let at = y as usize * row + x as usize * 4;
            let [red, green, blue, alpha] = pixel.0;
            let premultiplied = |value: u8| ((u32::from(value) * u32::from(alpha) + 127) / 255) as u8;
            bytes.get_mut(at..at + 4)?.copy_from_slice(&[
                premultiplied(red),
                premultiplied(green),
                premultiplied(blue),
                alpha,
            ]);
        }
        bitmap.picture()
    }
}
