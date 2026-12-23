//! The images a video's picture is composed from, y up. Core Image keeps a recipe and draws it at
//! the end; here each step is drawn when it is asked for.

use std::sync::Arc;

use tiny_skia::{BlendMode, Pixmap, PremultipliedColorU8};

use super::bitmap::{Color, place};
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

    /// Every picture drawn smaller is averaged down.
    pub(crate) fn downsampled(&self, transform: CGAffineTransform) -> Self {
        self.transformed(transform)
    }

    /// Draws what shows inside `area` (whole pixels) on `target`, which covers it.
    fn draw(&self, target: &mut Pixmap, area: CGRect) {
        // The layer's space to the target's pixels.
        let down = CGAffineTransform {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: -1.0,
            tx: -area.origin.x,
            ty: area.origin.y + area.size.height,
        };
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
                let whole = CGRect {
                    origin: CGPoint { x: 0.0, y: 0.0 },
                    size: CGSize { width: f64::from(pixels.width()), height: f64::from(pixels.height()) },
                };
                let all = moved(whole, *placement);
                let own = self.area.unwrap_or(all);
                let cut = own.origin.x > all.origin.x + 1e-6
                    || own.origin.y > all.origin.y + 1e-6
                    || own.origin.x + own.size.width < all.origin.x + all.size.width - 1e-6
                    || own.origin.y + own.size.height < all.origin.y + all.size.height - 1e-6;
                let clip = cut
                    .then(|| {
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
                    })
                    .flatten();
                place(target, pixels, placement.then(down), BlendMode::SourceOver, clip.as_ref());
            }
        }
    }

    /// This layer's pixels over `area`, transparent where it does not show.
    fn drawn(&self, area: CGRect) -> Option<Pixmap> {
        let mut target = Pixmap::new(area.size.width as u32, area.size.height as u32)?;
        self.draw(&mut target, area);
        Some(target)
    }

    /// This image drawn once over whole pixels, so drawing it again costs no more than copying it.
    /// `None` when nothing of it shows.
    pub(crate) fn flattened(&self) -> Option<Self> {
        let area = outward(self.extent());
        let pixels = self.drawn(area)?;
        let shows = pixels.pixels().iter().any(|pixel| pixel.alpha() > 0);
        shows.then(|| Self::placed(Arc::new(pixels), area.origin.x, area.origin.y))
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

    /// What `mask` (gray) shows of this image, transparent elsewhere.
    pub(crate) fn masked(&self, mask: &Layer) -> Self {
        let area = outward(intersection(self.area.unwrap_or_else(|| mask.extent()), mask.extent()));
        let (Some(mut target), Some(mask)) = (self.drawn(area), mask.drawn(area)) else { return Self::clear() };
        for (pixel, shown) in target.pixels_mut().iter_mut().zip(mask.pixels()) {
            let share = u32::from(shown.red());
            if share == 255 {
                continue;
            }
            let part = |value: u8| ((u32::from(value) * share + 127) / 255) as u8;
            // Every channel shrinks by the same share, so none passes the opacity.
            *pixel = PremultipliedColorU8::from_rgba(
                part(pixel.red()),
                part(pixel.green()),
                part(pixel.blue()),
                part(pixel.alpha()),
            )
            .unwrap_or(PremultipliedColorU8::TRANSPARENT);
        }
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
