//! A bitmap that owns its pixels, its colors and paths.

use std::cell::RefCell;

use image::imageops::FilterType;
use tiny_skia::{
    BlendMode, FillRule, FilterQuality, Mask, Paint, PathBuilder, Pixmap, PixmapPaint, PixmapRef, Rect, Shader, Stroke,
    Transform,
};

use super::picture::Picture;
use super::text::Line;
use super::upright;
use crate::geometry::{CGAffineTransform, CGPoint, CGRect};

/// A color.
#[derive(Debug, Clone, Copy)]
pub struct Color {
    red: f64,
    green: f64,
    blue: f64,
    alpha: f64,
}

impl Color {
    pub fn srgb(red: f64, green: f64, blue: f64, alpha: f64) -> Self {
        Self { red, green, blue, alpha }
    }

    pub(crate) fn gray(gray: f64, alpha: f64) -> Self {
        Self::srgb(gray, gray, gray, alpha)
    }

    /// This color with its opacity multiplied by `share`.
    pub(crate) fn faded(&self, share: f64) -> Self {
        Self { alpha: self.alpha * share, ..*self }
    }

    pub(super) fn skia(&self) -> tiny_skia::Color {
        let channel = |value: f64| value.clamp(0.0, 1.0) as f32;
        tiny_skia::Color::from_rgba(channel(self.red), channel(self.green), channel(self.blue), channel(self.alpha))
            .unwrap_or(tiny_skia::Color::TRANSPARENT)
    }
}

/// How far the control points of a quarter circle are from its ends, for radius 1.
const ROUND: f64 = 0.552_284_749_8;

pub(crate) struct Path(RefCell<PathBuilder>);

impl Path {
    pub(crate) fn new() -> Self {
        Self(RefCell::new(PathBuilder::new()))
    }

    pub(crate) fn move_to(&self, to: CGPoint) {
        self.0.borrow_mut().move_to(to.x as f32, to.y as f32);
    }

    pub(crate) fn line_to(&self, to: CGPoint) {
        self.0.borrow_mut().line_to(to.x as f32, to.y as f32);
    }

    pub(crate) fn curve_to(&self, first: CGPoint, second: CGPoint, to: CGPoint) {
        self.0.borrow_mut().cubic_to(
            first.x as f32,
            first.y as f32,
            second.x as f32,
            second.y as f32,
            to.x as f32,
            to.y as f32,
        );
    }

    pub(crate) fn close(&self) {
        self.0.borrow_mut().close();
    }

    pub(crate) fn add_polygon(&self, points: &[CGPoint]) {
        let Some((first, rest)) = points.split_first() else { return };
        self.move_to(*first);
        for point in rest {
            self.line_to(*point);
        }
        self.close();
    }

    /// `None` for a path with nothing in it.
    fn finished(&self) -> Option<tiny_skia::Path> {
        self.0.borrow().clone().finish()
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Blend {
    DestinationOut,
    SourceIn,
}

#[derive(Clone)]
struct State {
    /// User space (y up) to pixels (y down).
    transform: CGAffineTransform,
    fill: Color,
    stroke: Color,
    line_width: f64,
    blend: BlendMode,
    shadow: Option<(f64, Color)>,
    clip: Option<Mask>,
}

#[derive(Clone, Copy, PartialEq)]
enum Order {
    Rgba,
    Bgra,
    Gray,
}

/// A bitmap, y up.
pub struct Bitmap {
    pixels: RefCell<Pixmap>,
    state: RefCell<State>,
    /// How [`Bitmap::pixel`] answers.
    order: Order,
}

pub(super) fn skia(transform: CGAffineTransform) -> Transform {
    Transform::from_row(
        transform.a as f32,
        transform.b as f32,
        transform.c as f32,
        transform.d as f32,
        transform.tx as f32,
        transform.ty as f32,
    )
}

/// Draws `source` through `placement` (its pixels, y down, to `target`'s). One drawn smaller is
/// first averaged down to its size, so thin lines do not vanish between two samples.
pub(super) fn place(
    target: &mut Pixmap,
    source: &Pixmap,
    placement: CGAffineTransform,
    blend: BlendMode,
    clip: Option<&Mask>,
) {
    if blend == BlendMode::SourceOver && clip.is_none() && upright::draw(target, source, placement) {
        return;
    }
    let across = placement.a.hypot(placement.b);
    let along = placement.c.hypot(placement.d);
    let side = |pixels: u32, scale: f64| (f64::from(pixels) * scale).round().max(1.0) as u32;
    let (width, height) = (side(source.width(), across.min(1.0)), side(source.height(), along.min(1.0)));
    let smaller = (width < source.width() || height < source.height())
        .then(|| averaged(source.as_ref(), width, height))
        .flatten();
    let source_width = f64::from(source.width());
    let source_height = f64::from(source.height());
    let source = smaller.as_ref().unwrap_or(source);
    let back = CGAffineTransform {
        a: source_width / f64::from(source.width()),
        b: 0.0,
        c: 0.0,
        d: source_height / f64::from(source.height()),
        tx: 0.0,
        ty: 0.0,
    };
    let placement = back.then(placement);
    // On whole pixels every pixel lands on one of the target's: nothing to blend between them.
    let whole = |value: f64| (value - value.round()).abs() < 1e-4;
    let exact = [placement.a, placement.b, placement.c, placement.d, placement.tx, placement.ty].map(whole)
        == [true; 6]
        && (placement.a * placement.d - placement.b * placement.c).abs().round() == 1.0;
    let quality = if exact { FilterQuality::Nearest } else { FilterQuality::Bilinear };
    let paint = PixmapPaint { opacity: 1.0, blend_mode: blend, quality };
    target.draw_pixmap(0, 0, source.as_ref(), &paint, skia(placement), clip);
}

fn averaged(source: PixmapRef<'_>, width: u32, height: u32) -> Option<Pixmap> {
    let pixels =
        image::ImageBuffer::<image::Rgba<u8>, &[u8]>::from_raw(source.width(), source.height(), source.data())?;
    let resized = image::imageops::resize(&pixels, width, height, FilterType::Triangle);
    let mut data = resized.into_raw();
    // Each channel is rounded alone; a premultiplied color never passes its opacity.
    for pixel in data.chunks_exact_mut(4) {
        let alpha = pixel[3];
        for channel in &mut pixel[..3] {
            *channel = (*channel).min(alpha);
        }
    }
    Pixmap::from_vec(data, tiny_skia::IntSize::from_wh(width, height)?)
}

fn oval(area: CGRect) -> Option<tiny_skia::Path> {
    PathBuilder::from_oval(skia_rect(area)?)
}

fn skia_rect(area: CGRect) -> Option<Rect> {
    let (x, y) = (area.origin.x, area.origin.y);
    Rect::from_ltrb(x as f32, y as f32, (x + area.size.width) as f32, (y + area.size.height) as f32)
}

impl Bitmap {
    fn new(width: usize, height: usize, order: Order) -> Option<Self> {
        let mut pixels = Pixmap::new(u32::try_from(width).ok()?, u32::try_from(height).ok()?)?;
        if order == Order::Gray {
            pixels.fill(tiny_skia::Color::BLACK);
        }
        let state = State {
            transform: CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: -1.0, tx: 0.0, ty: height as f64 },
            fill: Color::gray(0.0, 1.0),
            stroke: Color::gray(0.0, 1.0),
            line_width: 1.0,
            blend: BlendMode::SourceOver,
            shadow: None,
            clip: None,
        };
        Some(Self { pixels: RefCell::new(pixels), state: RefCell::new(state), order })
    }

    /// Transparent sRGB.
    pub fn rgba(width: usize, height: usize) -> Option<Self> {
        Self::new(width, height, Order::Rgba)
    }

    /// Transparent sRGB, read back as BGRA.
    pub fn bgra(width: usize, height: usize) -> Option<Self> {
        Self::new(width, height, Order::Bgra)
    }

    /// Gray without alpha.
    pub(crate) fn gray(width: usize, height: usize) -> Option<Self> {
        Self::new(width, height, Order::Gray)
    }

    pub fn picture(&self) -> Option<Picture> {
        Some(Picture::from_pixmap(self.pixels.borrow().clone()))
    }

    /// The pixel's four bytes (one for gray) at `x`, `y`, rows from the top.
    pub fn pixel(&self, x: usize, y: usize) -> Option<[u8; 4]> {
        let pixels = self.pixels.borrow();
        let pixel = pixels.pixel(u32::try_from(x).ok()?, u32::try_from(y).ok()?)?;
        Some(match self.order {
            Order::Rgba => [pixel.red(), pixel.green(), pixel.blue(), pixel.alpha()],
            Order::Bgra => [pixel.blue(), pixel.green(), pixel.red(), pixel.alpha()],
            Order::Gray => [pixel.red(), 0, 0, 0],
        })
    }

    pub fn draw(&self, picture: &Picture, area: CGRect) {
        let (width, height) = (picture.width() as f64, picture.height() as f64);
        let state = self.state.borrow();
        // The picture's top row lies along the area's upper edge.
        let into = CGAffineTransform {
            a: area.size.width / width,
            b: 0.0,
            c: 0.0,
            d: -area.size.height / height,
            tx: area.origin.x,
            ty: area.origin.y + area.size.height,
        };
        let placement = into.then(state.transform);
        place(&mut self.pixels.borrow_mut(), picture.pixmap(), placement, state.blend, state.clip.as_ref());
    }

    pub(crate) fn saved(&self, draw: impl FnOnce()) {
        let state = self.state.borrow().clone();
        draw();
        self.state.replace(state);
    }

    pub fn translate(&self, x: f64, y: f64) {
        self.concat(CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: x, ty: y });
    }

    pub fn scale(&self, x: f64, y: f64) {
        self.concat(CGAffineTransform { a: x, b: 0.0, c: 0.0, d: y, tx: 0.0, ty: 0.0 });
    }

    pub fn rotate(&self, angle: f64) {
        let (sin, cos) = angle.sin_cos();
        self.concat(CGAffineTransform { a: cos, b: sin, c: -sin, d: cos, tx: 0.0, ty: 0.0 });
    }

    pub(crate) fn concat(&self, transform: CGAffineTransform) {
        let mut state = self.state.borrow_mut();
        state.transform = transform.then(state.transform);
    }

    /// Pictures are always drawn with the best quality there is here.
    pub(crate) fn set_high_quality(&self) {}

    pub(crate) fn set_blend(&self, blend: Blend) {
        self.state.borrow_mut().blend = match blend {
            Blend::DestinationOut => BlendMode::DestinationOut,
            Blend::SourceIn => BlendMode::SourceIn,
        };
    }

    pub(crate) fn set_fill(&self, color: &Color) {
        self.state.borrow_mut().fill = *color;
    }

    pub(crate) fn set_stroke(&self, color: &Color) {
        self.state.borrow_mut().stroke = *color;
    }

    pub(crate) fn set_line_width(&self, width: f64) {
        self.state.borrow_mut().line_width = width;
    }

    pub(crate) fn set_shadow(&self, blur: f64, color: &Color) {
        self.state.borrow_mut().shadow = Some((blur, *color));
    }

    pub(crate) fn fill_rect(&self, area: CGRect) {
        self.fill(skia_rect(area).map(PathBuilder::from_rect));
    }

    pub(crate) fn fill_ellipse(&self, area: CGRect) {
        self.fill(oval(area));
    }

    pub(crate) fn stroke_ellipse(&self, area: CGRect) {
        let Some(path) = oval(area) else { return };
        let state = self.state.borrow();
        let stroke = Stroke { width: state.line_width as f32, ..Stroke::default() };
        let mut pixels = self.pixels.borrow_mut();
        if let Some((blur, color)) = &state.shadow {
            shadow(&mut pixels, &path, &stroke, &state, *blur, color);
        }
        let paint = paint(&state.stroke, state.blend);
        pixels.stroke_path(&path, &paint, &stroke, skia(state.transform), state.clip.as_ref());
    }

    pub(crate) fn fill_path(&self, path: &Path) {
        self.fill(path.finished());
    }

    fn fill(&self, path: Option<tiny_skia::Path>) {
        let Some(path) = path else { return };
        let state = self.state.borrow();
        let paint = paint(&state.fill, state.blend);
        let transform = skia(state.transform);
        self.pixels.borrow_mut().fill_path(&path, &paint, FillRule::Winding, transform, state.clip.as_ref());
    }

    pub(crate) fn clip(&self, path: &Path) {
        let mut state = self.state.borrow_mut();
        let transform = skia(state.transform);
        let size = {
            let pixels = self.pixels.borrow();
            (pixels.width(), pixels.height())
        };
        let path = path.finished();
        if let (Some(mask), Some(path)) = (&mut state.clip, &path) {
            mask.intersect_path(path, FillRule::Winding, true, transform);
            return;
        }
        // An empty path shows nothing.
        let mut mask = Mask::new(size.0, size.1);
        if let (Some(mask), Some(path)) = (&mut mask, &path) {
            mask.fill_path(path, FillRule::Winding, true, transform);
        }
        state.clip = mask;
    }

    /// Fills `area` with round corners of `radius`, at most half its shorter side.
    pub(crate) fn fill_rounded_rect(&self, area: CGRect, radius: f64) {
        let radius = radius.min(area.size.width / 2.0).min(area.size.height / 2.0).max(0.0);
        let (left, bottom) = (area.origin.x, area.origin.y);
        let (right, top) = (left + area.size.width, bottom + area.size.height);
        let at = |x: f64, y: f64| CGPoint { x, y };
        let near = radius * (1.0 - ROUND);
        let path = Path::new();
        path.move_to(at(left + radius, bottom));
        path.line_to(at(right - radius, bottom));
        path.curve_to(at(right - near, bottom), at(right, bottom + near), at(right, bottom + radius));
        path.line_to(at(right, top - radius));
        path.curve_to(at(right, top - near), at(right - near, top), at(right - radius, top));
        path.line_to(at(left + radius, top));
        path.curve_to(at(left + near, top), at(left, top - near), at(left, top - radius));
        path.line_to(at(left, bottom + radius));
        path.curve_to(at(left, bottom + near), at(left + near, bottom), at(left + radius, bottom));
        path.close();
        self.fill_path(&path);
    }

    /// Draws a line of text with its baseline starting at `x`, `y`. Text is always upright: only
    /// where it starts follows the bitmap's transform.
    pub(crate) fn draw_line(&self, line: &Line, x: f64, y: f64) {
        let start = self.state.borrow().transform.point(x, y);
        line.draw(&mut self.pixels.borrow_mut(), start);
    }
}

fn paint(color: &Color, blend: BlendMode) -> Paint<'static> {
    Paint { shader: Shader::SolidColor(color.skia()), blend_mode: blend, anti_alias: true, ..Paint::default() }
}

/// The soft shadow of a stroke, right under it. `blur` is in pixels: a shadow does not follow the
/// transform.
fn shadow(pixels: &mut Pixmap, path: &tiny_skia::Path, stroke: &Stroke, state: &State, blur: f64, color: &Color) {
    let transform = skia(state.transform);
    let sigma = (blur / 2.0) as f32;
    let room = (sigma * 3.0).ceil() + stroke.width * state.transform.a.hypot(state.transform.b) as f32 + 1.0;
    let Some(bounds) = path.bounds().transform(transform) else { return };
    let (left, top) = ((bounds.left() - room).floor(), (bounds.top() - room).floor());
    let side = |length: f32| (length + 2.0 * room).ceil().max(1.0) as u32 + 1;
    let Some(mut alone) = Pixmap::new(side(bounds.width()), side(bounds.height())) else { return };
    alone.stroke_path(path, &paint(color, BlendMode::SourceOver), stroke, transform.post_translate(-left, -top), None);
    if sigma > 0.0 {
        let (width, height) = (alone.width(), alone.height());
        let Some(sharp) = image::RgbaImage::from_raw(width, height, alone.take()) else { return };
        let mut soft = image::imageops::blur(&sharp, sigma).into_raw();
        for pixel in soft.chunks_exact_mut(4) {
            let alpha = pixel[3];
            pixel[..3].iter_mut().for_each(|channel| *channel = (*channel).min(alpha));
        }
        let Some(soft) = tiny_skia::IntSize::from_wh(width, height).and_then(|size| Pixmap::from_vec(soft, size))
        else {
            return;
        };
        alone = soft;
    }
    let paint = PixmapPaint { blend_mode: state.blend, ..PixmapPaint::default() };
    pixels.draw_pixmap(left as i32, top as i32, alone.as_ref(), &paint, Transform::identity(), state.clip.as_ref());
}
