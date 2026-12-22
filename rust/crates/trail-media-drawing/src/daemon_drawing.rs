//! A video's card, as Finder and Quick Look show it.

use image::RgbaImage;
use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use trail_logging::LogValue;

use crate::LOG;
use crate::native::{Bitmap, Color, Font, Path, Picture, Typesetter};

/// `image` with a dark capsule in its lower left: a play triangle and `length` (`m:ss`).
pub fn video_badge(image: &RgbaImage, length: Option<&str>) -> Option<RgbaImage> {
    let badged = draw(&Picture::from_rgba(image)?, length);
    if badged.is_none() {
        LOG.debug("Video badge not drawn", &[("width", LogValue::public(image.width()))]);
    }
    badged?.rgba()
}

fn draw(image: &Picture, length: Option<&str>) -> Option<Picture> {
    let (width, height) = (image.width(), image.height());
    let bitmap = Bitmap::rgba(width, height)?;
    bitmap.draw(
        image,
        CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: CGSize { width: width as f64, height: height as f64 } },
    );

    let unit = width.max(height) as f64 / 512.0;
    let font_size = 22.0 * unit;
    let line = length.and_then(|text| {
        let font = Font::emphasized_system(font_size);
        let typesetter = Typesetter::new(text, &font, &Color::gray(1.0, 1.0))?;
        typesetter.line(0, text.encode_utf16().count())
    });
    let text_width = line.as_ref().map_or(0.0, |line| line.width());
    let triangle = 16.0 * unit;
    let padding = 12.0 * unit;
    let gap = if line.is_none() { 0.0 } else { 8.0 * unit };
    let badge = CGRect {
        origin: CGPoint { x: 16.0 * unit, y: 16.0 * unit },
        size: CGSize { width: padding * 2.0 + triangle + gap + text_width, height: 40.0 * unit },
    };
    bitmap.set_fill(&Color::gray(0.0, 0.62));
    bitmap.fill_rounded_rect(badge, badge.size.height / 2.0);

    let middle = badge.origin.y + badge.size.height / 2.0;
    let top = middle + triangle / 2.0;
    let left = badge.origin.x + padding;
    bitmap.set_fill(&Color::gray(1.0, 1.0));
    let play = Path::new();
    play.add_polygon(&[
        CGPoint { x: left, y: top },
        CGPoint { x: left + triangle * 0.9, y: middle },
        CGPoint { x: left, y: top - triangle },
    ]);
    bitmap.fill_path(&play);

    if let Some(line) = line {
        bitmap.draw_line(&line, left + triangle + gap, middle - font_size * 0.36);
    }
    bitmap.picture()
}
