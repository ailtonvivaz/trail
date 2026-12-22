//! CoreGraphics and ImageIO behind a safe interface: PDF pages, bitmap canvases and PNG.
#![allow(unsafe_code)]

use std::path::Path;

use objc2_core_foundation::{CFData, CFMutableData, CFRetained, CFString, CFURL, CGFloat, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextCreateImage, CGBlendMode, CGColorSpace, CGContext, CGImage, CGImageAlphaInfo,
    CGImageByteOrderInfo, CGPDFBox, CGPDFDocument, CGPDFPage,
};
use objc2_image_io::{CGImageDestination, CGImageSource};

/// Premultiplied RGBA with the bytes in that order.
pub(crate) const RGBA_BIG_ENDIAN: u32 = CGImageAlphaInfo::PremultipliedLast.0 | CGImageByteOrderInfo::Order32Big.0;
/// Premultiplied RGBA in the host's default byte order.
pub(crate) const PREMULTIPLIED_LAST: u32 = CGImageAlphaInfo::PremultipliedLast.0;

fn rect(x: f64, y: f64, width: f64, height: f64) -> CGRect {
    CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } }
}

fn byte_count(width: usize, height: usize) -> Option<usize> {
    width.checked_mul(height)?.checked_mul(4)
}

/// The first page of a PDF file.
pub(crate) struct PdfPage {
    page: CFRetained<CGPDFPage>,
    // The page belongs to its document.
    _document: CFRetained<CGPDFDocument>,
}

impl PdfPage {
    pub(crate) fn open(path: &Path) -> Option<Self> {
        let url = CFURL::from_file_path(path)?;
        let document = CGPDFDocument::with_url(Some(&url))?;
        let page = CGPDFDocument::page(Some(&document), 1)?;
        Some(Self { page, _document: document })
    }

    /// The media box as origin and size, with a non-negative size.
    pub(crate) fn media_box(&self) -> (f64, f64, f64, f64) {
        let media = CGPDFPage::box_rect(Some(&self.page), CGPDFBox::MediaBox);
        let (width, height) = (media.size.width, media.size.height);
        let x = media.origin.x + width.min(0.0);
        let y = media.origin.y + height.min(0.0);
        (x, y, width.abs(), height.abs())
    }
}

/// A decoded image.
pub(crate) struct Picture(CFRetained<CGImage>);

impl Picture {
    pub(crate) fn decode(png: &[u8]) -> Option<Self> {
        let data = CFData::from_bytes(png);
        // SAFETY: no options dictionary is passed, and `data` outlives the call.
        let source = unsafe { CGImageSource::with_data(&data, None) }?;
        // SAFETY: no options dictionary is passed.
        unsafe { source.image_at_index(0, None) }.map(Self)
    }

    pub(crate) fn width(&self) -> usize {
        CGImage::width(Some(&self.0))
    }

    pub(crate) fn height(&self) -> usize {
        CGImage::height(Some(&self.0))
    }

    /// The image drawn into `width` × `height` pixels of four bytes each, top row first.
    pub(crate) fn pixels(&self, width: usize, height: usize, bitmap_info: u32) -> Option<Vec<u8>> {
        let mut pixels = vec![0u8; byte_count(width, height)?];
        {
            let space = CGColorSpace::new_device_rgb()?;
            // SAFETY: `pixels` holds `height` rows of `width * 4` bytes and outlives the context,
            // which is dropped at the end of this block.
            let context = unsafe {
                CGBitmapContextCreate(
                    pixels.as_mut_ptr().cast(),
                    width,
                    height,
                    8,
                    width * 4,
                    Some(&space),
                    bitmap_info,
                )
            }?;
            CGContext::draw_image(Some(&context), rect(0.0, 0.0, width as f64, height as f64), Some(&self.0));
        }
        Some(pixels)
    }

    /// An image over `pixels` (premultiplied RGBA, top row first).
    pub(crate) fn from_rgba(mut pixels: Vec<u8>, width: usize, height: usize) -> Option<Self> {
        if pixels.len() != byte_count(width, height)? {
            return None;
        }
        let space = CGColorSpace::new_device_rgb()?;
        // SAFETY: `pixels` holds `height` rows of `width * 4` bytes and outlives the context; the
        // image made from it has its own copy.
        let context = unsafe {
            CGBitmapContextCreate(
                pixels.as_mut_ptr().cast(),
                width,
                height,
                8,
                width * 4,
                Some(&space),
                RGBA_BIG_ENDIAN,
            )
        }?;
        let image = CGBitmapContextCreateImage(Some(&context));
        drop(context);
        image.map(Self)
    }

    fn png(&self) -> Option<Vec<u8>> {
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
}

/// A transparent RGBA bitmap in CoreGraphics' own space, y up.
pub(crate) struct Canvas(CFRetained<CGContext>);

impl Canvas {
    pub(crate) fn new(width: usize, height: usize) -> Option<Self> {
        let space = CGColorSpace::new_device_rgb()?;
        // SAFETY: a null buffer with zero bytes per row asks CoreGraphics to own the memory.
        let context =
            unsafe { CGBitmapContextCreate(std::ptr::null_mut(), width, height, 8, 0, Some(&space), RGBA_BIG_ENDIAN) }?;
        CGContext::clear_rect(Some(&context), rect(0.0, 0.0, width as f64, height as f64));
        Some(Self(context))
    }

    pub(crate) fn draw_picture(&self, picture: &Picture, x: f64, y: f64, width: f64, height: f64) {
        CGContext::draw_image(Some(&self.0), rect(x, y, width, height), Some(&picture.0));
    }

    /// Draws the page scaled by `scale`, its media box origin at the canvas origin.
    pub(crate) fn draw_page(&self, page: &PdfPage, scale: CGFloat) {
        let (min_x, min_y, _, _) = page.media_box();
        CGContext::save_g_state(Some(&self.0));
        CGContext::scale_ctm(Some(&self.0), scale, scale);
        CGContext::translate_ctm(Some(&self.0), -min_x, -min_y);
        CGContext::draw_pdf_page(Some(&self.0), Some(&page.page));
        CGContext::restore_g_state(Some(&self.0));
    }

    /// Draws `picture` at `width` × `height` after moving the origin to `(x, y)` and turning by
    /// `angle` radians.
    pub(crate) fn draw_turned(&self, picture: &Picture, x: f64, y: f64, angle: f64, width: f64, height: f64) {
        CGContext::save_g_state(Some(&self.0));
        CGContext::translate_ctm(Some(&self.0), x, y);
        CGContext::rotate_ctm(Some(&self.0), angle);
        self.draw_picture(picture, 0.0, 0.0, width, height);
        CGContext::restore_g_state(Some(&self.0));
    }

    /// Keeps of what is drawn only what `mask` covers.
    pub(crate) fn keep_inside(&self, mask: &Picture, width: f64, height: f64) {
        CGContext::set_blend_mode(Some(&self.0), CGBlendMode::DestinationIn);
        self.draw_picture(mask, 0.0, 0.0, width, height);
        CGContext::set_blend_mode(Some(&self.0), CGBlendMode::Normal);
    }

    pub(crate) fn png(&self) -> Option<Vec<u8>> {
        Picture(CGBitmapContextCreateImage(Some(&self.0))?).png()
    }
}

#[cfg(test)]
pub(crate) mod fixtures;
