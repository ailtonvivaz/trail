//! A bitmap context that owns its pixels (or draws on a locked pixel buffer), its colors and paths.

use std::ffi::c_void;

use objc2_core_foundation::{CFRetained, CGAffineTransform, CGFloat, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextCreateImage, CGBitmapContextGetBytesPerRow, CGBitmapContextGetData,
    CGBlendMode, CGColor, CGColorSpace, CGContext, CGImageAlphaInfo, CGImageByteOrderInfo, CGInterpolationQuality,
    CGMutablePath, CGPath,
};

use super::picture::Picture;
use super::srgb_space;
use super::text::Line;

const RGBA: u32 = CGImageAlphaInfo::PremultipliedLast.0;
const BGRA: u32 = CGImageAlphaInfo::PremultipliedFirst.0 | CGImageByteOrderInfo::Order32Little.0;

/// A color.
pub struct Color(CFRetained<CGColor>);

impl Color {
    pub fn srgb(red: f64, green: f64, blue: f64, alpha: f64) -> Self {
        Self(CGColor::new_srgb(red, green, blue, alpha))
    }

    pub(crate) fn gray(gray: f64, alpha: f64) -> Self {
        Self(CGColor::new_generic_gray(gray, alpha))
    }

    /// This color with its opacity multiplied by `share`.
    pub(crate) fn faded(&self, share: f64) -> Self {
        let alpha = CGColor::alpha(Some(&self.0)) * share;
        Self(CGColor::new_copy_with_alpha(Some(&self.0), alpha).unwrap_or_else(|| self.0.clone()))
    }

    pub(super) fn cg(&self) -> &CGColor {
        &self.0
    }
}

pub(crate) struct Path(CFRetained<CGMutablePath>);

impl Path {
    pub(crate) fn new() -> Self {
        Self(CGMutablePath::new())
    }

    pub(crate) fn move_to(&self, to: CGPoint) {
        // SAFETY: a null transform is allowed, and the path is ours.
        unsafe { CGMutablePath::move_to_point(Some(&self.0), std::ptr::null(), to.x, to.y) };
    }

    pub(crate) fn line_to(&self, to: CGPoint) {
        // SAFETY: a null transform is allowed, and the path is ours.
        unsafe { CGMutablePath::add_line_to_point(Some(&self.0), std::ptr::null(), to.x, to.y) };
    }

    pub(crate) fn curve_to(&self, first: CGPoint, second: CGPoint, to: CGPoint) {
        // SAFETY: a null transform is allowed, and the path is ours.
        unsafe {
            CGMutablePath::add_curve_to_point(
                Some(&self.0),
                std::ptr::null(),
                first.x,
                first.y,
                second.x,
                second.y,
                to.x,
                to.y,
            )
        };
    }

    pub(crate) fn close(&self) {
        CGMutablePath::close_subpath(Some(&self.0));
    }

    pub(crate) fn add_polygon(&self, points: &[CGPoint]) {
        let Some((first, rest)) = points.split_first() else { return };
        self.move_to(*first);
        for point in rest {
            self.line_to(*point);
        }
        self.close();
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Blend {
    DestinationOut,
    SourceIn,
}

/// A bitmap context, y up.
pub struct Bitmap(CFRetained<CGContext>);

impl Bitmap {
    fn owned(width: usize, height: usize, space: &CGColorSpace, info: u32) -> Option<Self> {
        // SAFETY: a null buffer with zero bytes per row asks CoreGraphics to own the memory.
        let context = unsafe { CGBitmapContextCreate(std::ptr::null_mut(), width, height, 8, 0, Some(space), info) }?;
        Some(Self(context))
    }

    /// Transparent sRGB, premultiplied RGBA.
    pub fn rgba(width: usize, height: usize) -> Option<Self> {
        Self::owned(width, height, &*srgb_space()?, RGBA)
    }

    /// Transparent sRGB, premultiplied 32BGRA.
    pub fn bgra(width: usize, height: usize) -> Option<Self> {
        Self::owned(width, height, &*srgb_space()?, BGRA)
    }

    /// Gray without alpha.
    pub(crate) fn gray(width: usize, height: usize) -> Option<Self> {
        Self::owned(width, height, &*CGColorSpace::new_device_gray()?, CGImageAlphaInfo::None.0)
    }

    /// A 32BGRA context over memory that is not its own.
    ///
    /// # Safety
    ///
    /// `data` must hold `height` rows of `bytes_per_row` bytes and outlive the context.
    pub(super) unsafe fn over_bgra(
        data: *mut c_void,
        width: usize,
        height: usize,
        bytes_per_row: usize,
    ) -> Option<Self> {
        let space = srgb_space()?;
        // SAFETY: the caller's guarantee.
        let context = unsafe { CGBitmapContextCreate(data, width, height, 8, bytes_per_row, Some(&space), BGRA) }?;
        Some(Self(context))
    }

    pub fn context(&self) -> &CGContext {
        &self.0
    }

    pub fn picture(&self) -> Option<Picture> {
        CGBitmapContextCreateImage(Some(&self.0)).map(Picture::from_cg)
    }

    /// The pixel's four bytes (one for gray) at `x`, `y`, rows from the top.
    pub fn pixel(&self, x: usize, y: usize) -> Option<[u8; 4]> {
        let data = CGBitmapContextGetData(Some(&self.0)).cast::<u8>();
        let row = CGBitmapContextGetBytesPerRow(Some(&self.0));
        let width = objc2_core_graphics::CGBitmapContextGetWidth(Some(&self.0));
        let height = objc2_core_graphics::CGBitmapContextGetHeight(Some(&self.0));
        let bytes = objc2_core_graphics::CGBitmapContextGetBitsPerPixel(Some(&self.0)) / 8;
        if data.is_null() || x >= width || y >= height {
            return None;
        }
        let mut pixel = [0u8; 4];
        for (channel, value) in pixel.iter_mut().enumerate().take(bytes) {
            // SAFETY: `x` and `y` are inside the context, whose buffer has `height` rows of `row`
            // bytes.
            *value = unsafe { *data.add(y * row + x * bytes + channel) };
        }
        Some(pixel)
    }

    /// The context's pixels and the bytes of one of its rows, top row first.
    pub(super) fn bytes_mut(&mut self) -> Option<(&mut [u8], usize)> {
        let data = CGBitmapContextGetData(Some(&self.0)).cast::<u8>();
        let row = CGBitmapContextGetBytesPerRow(Some(&self.0));
        let length = row.checked_mul(objc2_core_graphics::CGBitmapContextGetHeight(Some(&self.0)))?;
        if data.is_null() {
            return None;
        }
        // SAFETY: the context's buffer has `height` rows of `row` bytes and lives as long as the
        // context, which `self` borrows mutably for as long as the slice.
        Some((unsafe { std::slice::from_raw_parts_mut(data, length) }, row))
    }

    pub fn draw(&self, picture: &Picture, area: CGRect) {
        CGContext::draw_image(Some(&self.0), area, Some(picture.cg()));
    }

    pub(crate) fn saved(&self, draw: impl FnOnce()) {
        CGContext::save_g_state(Some(&self.0));
        draw();
        CGContext::restore_g_state(Some(&self.0));
    }

    pub fn translate(&self, x: CGFloat, y: CGFloat) {
        CGContext::translate_ctm(Some(&self.0), x, y);
    }

    pub fn scale(&self, x: CGFloat, y: CGFloat) {
        CGContext::scale_ctm(Some(&self.0), x, y);
    }

    pub fn rotate(&self, angle: CGFloat) {
        CGContext::rotate_ctm(Some(&self.0), angle);
    }

    pub(crate) fn concat(&self, transform: CGAffineTransform) {
        CGContext::concat_ctm(Some(&self.0), transform);
    }

    pub(crate) fn set_high_quality(&self) {
        CGContext::set_interpolation_quality(Some(&self.0), CGInterpolationQuality::High);
    }

    pub(crate) fn set_blend(&self, blend: Blend) {
        let mode = match blend {
            Blend::DestinationOut => CGBlendMode::DestinationOut,
            Blend::SourceIn => CGBlendMode::SourceIn,
        };
        CGContext::set_blend_mode(Some(&self.0), mode);
    }

    pub(crate) fn set_fill(&self, color: &Color) {
        CGContext::set_fill_color_with_color(Some(&self.0), Some(color.cg()));
    }

    pub(crate) fn set_stroke(&self, color: &Color) {
        CGContext::set_stroke_color_with_color(Some(&self.0), Some(color.cg()));
    }

    pub(crate) fn set_line_width(&self, width: f64) {
        CGContext::set_line_width(Some(&self.0), width);
    }

    pub(crate) fn set_shadow(&self, blur: f64, color: &Color) {
        CGContext::set_shadow_with_color(Some(&self.0), CGSize { width: 0.0, height: 0.0 }, blur, Some(color.cg()));
    }

    pub(crate) fn fill_rect(&self, area: CGRect) {
        CGContext::fill_rect(Some(&self.0), area);
    }

    pub(crate) fn fill_ellipse(&self, area: CGRect) {
        CGContext::fill_ellipse_in_rect(Some(&self.0), area);
    }

    pub(crate) fn stroke_ellipse(&self, area: CGRect) {
        CGContext::stroke_ellipse_in_rect(Some(&self.0), area);
    }

    pub(crate) fn fill_path(&self, path: &Path) {
        CGContext::add_path(Some(&self.0), Some(&path.0));
        CGContext::fill_path(Some(&self.0));
    }

    pub(crate) fn clip(&self, path: &Path) {
        CGContext::add_path(Some(&self.0), Some(&path.0));
        CGContext::clip(Some(&self.0));
    }

    /// Fills `area` with round corners of `radius`, at most half its shorter side.
    pub(crate) fn fill_rounded_rect(&self, area: CGRect, radius: f64) {
        let radius = radius.min(area.size.width / 2.0).min(area.size.height / 2.0).max(0.0);
        // SAFETY: a null transform is allowed, and the radius fits the rect.
        let path = unsafe { CGPath::with_rounded_rect(area, radius, radius, std::ptr::null()) };
        CGContext::add_path(Some(&self.0), Some(&path));
        CGContext::fill_path(Some(&self.0));
    }

    /// Draws a line of text with its baseline starting at `x`, `y`.
    pub(crate) fn draw_line(&self, line: &Line, x: f64, y: f64) {
        CGContext::set_text_position(Some(&self.0), x, y);
        line.draw(&self.0);
    }
}
