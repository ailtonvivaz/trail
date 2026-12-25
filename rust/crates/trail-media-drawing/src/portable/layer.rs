//! The images a video's picture is composed from, y up. Core Image keeps a recipe and draws it at
//! the end; here each step is drawn when it is asked for.

use std::sync::Arc;

use tiny_skia::{BlendMode, Pixmap};

use super::bitmap::{Color, place};
use super::frame_canvas::PixelArea;
use super::picture::Picture;
use crate::geometry::{CGAffineTransform, CGPoint, CGRect, CGSize};
use crate::video_caption_strips::VideoCaptionStrips;

#[derive(Clone)]
enum Content {
    /// One color everywhere.
    Color(Color),
    /// A picture whose pixels (y down) `placement` takes to the layer's space (y up).
    Pixels { pixels: Arc<Pixmap>, placement: CGAffineTransform },
}

#[derive(Clone)]
pub(crate) struct Layer {
    content: Content,
    /// Nothing shows outside it.
    area: Option<CGRect>,
}

/// Whole pixels around `area`.
fn outward(area: CGRect) -> CGRect {
    let (left, bottom) = ((area.origin.x + 1e-6).floor(), (area.origin.y + 1e-6).floor());
    let right = (area.origin.x + area.size.width - 1e-6).ceil();
    let top = (area.origin.y + area.size.height - 1e-6).ceil();
    CGRect { origin: CGPoint { x: left, y: bottom }, size: CGSize { width: right - left, height: top - bottom } }
}

fn union(a: CGRect, b: CGRect) -> CGRect {
    let (left, bottom) = (a.origin.x.min(b.origin.x), a.origin.y.min(b.origin.y));
    let right = (a.origin.x + a.size.width).max(b.origin.x + b.size.width);
    let top = (a.origin.y + a.size.height).max(b.origin.y + b.size.height);
    CGRect { origin: CGPoint { x: left, y: bottom }, size: CGSize { width: right - left, height: top - bottom } }
}

fn intersection(a: CGRect, b: CGRect) -> CGRect {
    let (left, bottom) = (a.origin.x.max(b.origin.x), a.origin.y.max(b.origin.y));
    let right = (a.origin.x + a.size.width).min(b.origin.x + b.size.width);
    let top = (a.origin.y + a.size.height).min(b.origin.y + b.size.height);
    let size = CGSize { width: (right - left).max(0.0), height: (top - bottom).max(0.0) };
    CGRect { origin: CGPoint { x: left, y: bottom }, size }
}

/// The box around `area` once transformed.
fn moved(area: CGRect, transform: CGAffineTransform) -> CGRect {
    let (left, bottom) = (area.origin.x, area.origin.y);
    let (right, top) = (left + area.size.width, bottom + area.size.height);
    let corners = [(left, bottom), (right, bottom), (left, top), (right, top)].map(|(x, y)| transform.point(x, y));
    let least = |of: fn(&CGPoint) -> f64| corners.iter().map(of).fold(f64::INFINITY, f64::min);
    let most = |of: fn(&CGPoint) -> f64| corners.iter().map(of).fold(f64::NEG_INFINITY, f64::max);
    let origin = CGPoint { x: least(|corner| corner.x), y: least(|corner| corner.y) };
    let size = CGSize { width: most(|corner| corner.x) - origin.x, height: most(|corner| corner.y) - origin.y };
    CGRect { origin, size }
}

/// A layer's space (y up) to the pixels of `area` (y down).
fn down(area: CGRect) -> CGAffineTransform {
    CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: -1.0, tx: -area.origin.x, ty: area.origin.y + area.size.height }
}

impl Layer {
    pub(crate) fn of(picture: &Picture) -> Self {
        Self::placed(picture.shared(), 0.0, 0.0)
    }

    /// `pixels` with their lower left corner at `x`, `y`.
    fn placed(pixels: Arc<Pixmap>, x: f64, y: f64) -> Self {
        let (width, height) = (f64::from(pixels.width()), f64::from(pixels.height()));
        let placement = CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: -1.0, tx: x, ty: y + height };
        let area = CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } };
        Self { content: Content::Pixels { pixels, placement }, area: Some(area) }
    }

    pub(crate) fn color(red: f64, green: f64, blue: f64) -> Self {
        Self { content: Content::Color(Color::srgb(red, green, blue, 1.0)), area: None }
    }

    pub(crate) fn black() -> Self {
        Self::color(0.0, 0.0, 0.0)
    }

    pub(crate) fn clear() -> Self {
        Self { content: Content::Color(Color::gray(0.0, 0.0)), area: None }
    }

    /// Where it shows; empty for a color that shows everywhere.
    pub(crate) fn extent(&self) -> CGRect {
        self.area.unwrap_or_default()
    }

    pub(crate) fn cropped(&self, area: CGRect) -> Self {
        let area = self.area.map_or(area, |own| intersection(own, area));
        Self { content: self.content.clone(), area: Some(area) }
    }

    pub(crate) fn transformed(&self, transform: CGAffineTransform) -> Self {
        let content = match &self.content {
            Content::Color(color) => Content::Color(*color),
            Content::Pixels { pixels, placement } => {
                Content::Pixels { pixels: pixels.clone(), placement: placement.then(transform) }
            }
        };
        Self { content, area: self.area.map(|area| moved(area, transform)) }
    }

    /// Its pixels and what takes them to those of `area`. `None` for a color and for a picture that
    /// does not show whole.
    pub(super) fn placed_on(&self, area: CGRect) -> Option<(&Pixmap, CGAffineTransform)> {
        match &self.content {
            Content::Pixels { pixels, placement } if !self.is_cut(pixels, *placement) => {
                Some((pixels, placement.then(down(area))))
            }
            _ => None,
        }
    }

    /// Whether some of `pixels` is outside where the layer shows.
    fn is_cut(&self, pixels: &Pixmap, placement: CGAffineTransform) -> bool {
        let whole = CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize { width: f64::from(pixels.width()), height: f64::from(pixels.height()) },
        };
        let all = moved(whole, placement);
        self.area.is_some_and(|own| {
            own.origin.x > all.origin.x + 1e-6
                || own.origin.y > all.origin.y + 1e-6
                || own.origin.x + own.size.width < all.origin.x + all.size.width - 1e-6
                || own.origin.y + own.size.height < all.origin.y + all.size.height - 1e-6
        })
    }

    /// The whole pixels it is on, in a picture of `width` by `height`.
    pub(super) fn covered(&self, width: usize, height: usize) -> PixelArea {
        let area = outward(self.extent());
        let within = |value: f64, end: usize| value.clamp(0.0, end as f64) as usize;
        let top = height as f64 - (area.origin.y + area.size.height);
        PixelArea {
            columns: within(area.origin.x, width)..within(area.origin.x + area.size.width, width),
            rows: within(top, height)..within(top + area.size.height, height),
        }
    }

    /// The same image without the transparent pixels around what shows. `None` when nothing does.
    pub(super) fn trimmed(&self) -> Option<Self> {
        /// Transparent pixels left on each side, for the edges to be drawn the same at any size.
        const MARGIN: usize = 2;
        let Content::Pixels { pixels, placement } = &self.content else { return Some(self.clone()) };
        let width = pixels.width() as usize;
        let shows = |pixel: &tiny_skia::PremultipliedColorU8| pixel.alpha() > 0;
        let (mut left, mut right, mut top, mut bottom) = (width, 0, usize::MAX, 0);
        for (row, line) in pixels.pixels().chunks_exact(width).enumerate() {
            if let Some(first) = line.iter().position(shows) {
                left = left.min(first);
                right = right.max(line.iter().rposition(shows).unwrap_or(first) + 1);
                (top, bottom) = (top.min(row), row + 1);
            }
        }
        if left >= right {
            return None;
        }
        let (left, top) = (left.saturating_sub(MARGIN), top.saturating_sub(MARGIN));
        let (right, bottom) = ((right + MARGIN).min(width), (bottom + MARGIN).min(pixels.height() as usize));
        let part = CGRect {
            origin: CGPoint { x: left as f64, y: top as f64 },
            size: CGSize { width: (right - left) as f64, height: (bottom - top) as f64 },
        };
        let within = CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: left as f64, ty: top as f64 };
        let placement = within.then(*placement);
        let pixels = Picture::sharing(pixels.clone()).cropped(part)?.shared();
        let size = CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: part.size };
        Some(Self { content: Content::Pixels { pixels, placement }, area: Some(moved(size, placement)) })
    }

    /// Draws what shows inside `area` (whole pixels) on `target`, which covers it.
    pub(super) fn draw(&self, target: &mut Pixmap, area: CGRect) {
        let down = down(area);
        match &self.content {
            Content::Color(color) => {
                let shown = moved(self.area.map_or(area, |own| intersection(own, area)), down);
                let Some(rect) = tiny_skia::Rect::from_xywh(
                    shown.origin.x as f32,
                    shown.origin.y as f32,
                    shown.size.width as f32,
                    shown.size.height as f32,
                ) else {
                    return;
                };
                let paint = tiny_skia::Paint {
                    shader: tiny_skia::Shader::SolidColor(color.skia()),
                    ..tiny_skia::Paint::default()
                };
                target.fill_rect(rect, &paint, tiny_skia::Transform::identity(), None);
            }
            Content::Pixels { pixels, placement } => {
                let own = self.area.filter(|_| self.is_cut(pixels, *placement));
                let clip = own.and_then(|own| {
                    let mut mask = tiny_skia::Mask::new(target.width(), target.height())?;
                    let shown = moved(own, down);
                    let rect = tiny_skia::Rect::from_xywh(
                        shown.origin.x as f32,
                        shown.origin.y as f32,
                        shown.size.width as f32,
                        shown.size.height as f32,
                    )?;
                    let path = tiny_skia::PathBuilder::from_rect(rect);
                    mask.fill_path(&path, tiny_skia::FillRule::Winding, true, tiny_skia::Transform::identity());
                    Some(mask)
                });
                place(target, pixels, placement.then(down), BlendMode::SourceOver, clip.as_ref());
            }
        }
    }

    /// This layer's pixels over `area`, transparent where it does not show.
    pub(super) fn drawn(&self, area: CGRect) -> Option<Pixmap> {
        let mut target = Pixmap::new(area.size.width as u32, area.size.height as u32)?;
        self.draw(&mut target, area);
        Some(target)
    }

    pub(crate) fn picture(&self, area: CGRect) -> Option<Picture> {
        let area = outward(area);
        if let Content::Pixels { pixels, placement } = &self.content {
            let whole = Self::placed(pixels.clone(), area.origin.x, area.origin.y);
            let same = matches!(&whole.content, Content::Pixels { placement: other, .. } if other == placement);
            if same && self.area == Some(area) && whole.area == Some(area) {
                return Some(Picture::sharing(pixels.clone()));
            }
        }
        self.drawn(area).map(Picture::from_pixmap)
    }

    /// This image over `below`.
    pub(crate) fn over(&self, below: &Layer) -> Self {
        let area = match (self.area, below.area) {
            (Some(own), Some(other)) => outward(union(own, other)),
            (Some(area), None) | (None, Some(area)) => outward(area),
            // A color over a color: what is above, opaque or not, is all the renderers ask.
            (None, None) => return self.clone(),
        };
        let Some(mut target) = below.drawn(area) else { return self.clone() };
        self.draw(&mut target, area);
        Self::placed(Arc::new(target), area.origin.x, area.origin.y)
    }

    /// This picture with the caption said at `seconds` over it.
    pub(crate) fn captioned(self, captions: &VideoCaptionStrips, seconds: f64) -> Self {
        let Some(strip) = captions.strip(seconds) else { return self };
        let extent = self.extent();
        let caption = Layer::of(&strip.image).transformed(CGAffineTransform {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: strip.frame.origin.x,
            ty: strip.frame.origin.y,
        });
        caption.over(&self).cropped(extent)
    }
}
