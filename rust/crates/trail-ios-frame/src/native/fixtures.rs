//! PDF and PNG files the tests draw.

use std::path::Path;

use objc2_core_foundation::{CFURL, CGRect};
use objc2_core_graphics::{
    CGColor, CGContext, CGPDFContextBeginPage, CGPDFContextClose, CGPDFContextCreateWithURL, CGPDFContextEndPage,
};

use super::{Canvas, rect};

/// A one-page PDF of `width` × `height` points with one rectangle (x, y, width, height, y up)
/// filled in `color`.
pub(crate) fn write_pdf(path: &Path, width: f64, height: f64, fill: [f64; 4], color: [f64; 3]) {
    let media_box: CGRect = rect(0.0, 0.0, width, height);
    let url = CFURL::from_file_path(path).expect("a file URL");
    // SAFETY: `media_box` outlives the call and no auxiliary dictionary is passed.
    let context = unsafe { CGPDFContextCreateWithURL(Some(&url), &media_box, None) }.expect("a PDF context");
    // SAFETY: no page dictionary is passed.
    unsafe { CGPDFContextBeginPage(Some(&context), None) };
    let color = CGColor::new_generic_rgb(color[0], color[1], color[2], 1.0);
    CGContext::set_fill_color_with_color(Some(&context), Some(&color));
    CGContext::fill_rect(Some(&context), rect(fill[0], fill[1], fill[2], fill[3]));
    CGPDFContextEndPage(Some(&context));
    CGPDFContextClose(Some(&context));
}

/// The PNG of a square of one opaque color.
pub(crate) fn solid_png(side: usize, red: u8, green: u8, blue: u8) -> Vec<u8> {
    let canvas = Canvas::new(side, side).expect("a canvas");
    let color =
        CGColor::new_generic_rgb(f64::from(red) / 255.0, f64::from(green) / 255.0, f64::from(blue) / 255.0, 1.0);
    CGContext::set_fill_color_with_color(Some(&canvas.0), Some(&color));
    CGContext::fill_rect(Some(&canvas.0), rect(0.0, 0.0, side as f64, side as f64));
    canvas.png().expect("a PNG")
}

/// The PNG of an image whose pixels are black with these alphas, top row first.
pub(crate) fn alpha_png(alphas: &[Vec<u8>]) -> Vec<u8> {
    let (width, height) = (alphas[0].len(), alphas.len());
    let pixels = alphas.iter().flatten().flat_map(|alpha| [0, 0, 0, *alpha]).collect();
    super::Picture::from_rgba(pixels, width, height).and_then(|picture| picture.png()).expect("a PNG")
}
