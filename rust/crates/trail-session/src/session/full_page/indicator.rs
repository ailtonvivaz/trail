//! Transient indicators move over the edge of a list during a swipe. Only borrow a
//! clear strip from another frame when both sides show the same flat background.
//! Keep artwork, gradients and any edge without a matching unobstructed sample.

use image::RgbaImage;

#[derive(Clone, Copy, PartialEq)]
struct Band {
    start: usize,
    end: usize,
}

fn stripe(row: &[[u8; 4]]) -> Option<Band> {
    let background = row.first()?;
    let start = row.iter().position(|pixel| pixel != background)?;
    let end = row.iter().rposition(|pixel| pixel != background)? + 1;
    let inside = &row[start..end];
    (start >= 2 && end + 2 <= row.len() && inside.len() <= row.len() / 2 && !inside.contains(background))
        .then_some(Band { start, end })
}

/// A long narrow stem with a rounded cap, inset from the physical edge.
pub(super) fn clear_indicator(image: &mut RgbaImage, reference: &RgbaImage) {
    if image.dimensions() != reference.dimensions() {
        return;
    }
    let width = image.width() as usize;
    let margin = width / 40;
    if margin < 8 {
        return;
    }
    for offset in [0, width - margin] {
        let rows: Vec<_> = image
            .as_raw()
            .as_chunks::<4>()
            .0
            .chunks_exact(width)
            .map(|row| stripe(&row[offset..offset + margin]))
            .collect();
        let mut y = 0;
        while y < rows.len() {
            let first = y;
            let band = rows[y];
            while y < rows.len() && rows[y] == band {
                y += 1;
            }
            let Some(stem) = band else { continue };
            let thickness = stem.end - stem.start;
            if thickness < 3 || y - first < (thickness * 8).max(rows.len() / 32) {
                continue;
            }
            let cap = |band: Option<Band>| {
                band.is_some_and(|b| {
                    b.start >= stem.start && b.end <= stem.end && (b.start + b.end).abs_diff(stem.start + stem.end) <= 1
                })
            };
            let mut top = first;
            let mut bottom = y;
            while top > 0 && cap(rows[top - 1]) {
                top -= 1;
            }
            while bottom < rows.len() && cap(rows[bottom]) {
                bottom += 1;
            }
            if top == first && bottom == y {
                continue;
            }
            let range = |line| {
                let start = (line * width + offset) * 4;
                start..start + margin * 4
            };
            let clear = (top..bottom).all(|line| {
                let strip = &reference.as_raw()[range(line)];
                let background = &image.as_raw()[range(line)][..4];
                strip.chunks_exact(4).all(|pixel| pixel == background)
            });
            if clear {
                for line in top..bottom {
                    let pixels = range(line);
                    image.as_mut()[pixels.clone()].copy_from_slice(&reference.as_raw()[pixels]);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    #[test]
    fn only_a_rounded_indicator_over_a_verified_clear_margin_is_removed() {
        let clear = RgbaImage::from_pixel(640, 256, Rgba([240, 240, 240, 255]));
        let mut bar = clear.clone();
        for y in 40..200 {
            let inset = u32::from(y == 40 || y == 199);
            for x in 630 + inset..635 - inset {
                bar.put_pixel(x, y, Rgba([150, 150, 150, 255]));
            }
        }
        let mut artwork = clear.clone();
        artwork.put_pixel(633, 80, Rgba([10, 20, 30, 255]));
        let original = bar.clone();
        clear_indicator(&mut bar, &artwork);
        assert_eq!(bar, original);
        clear_indicator(&mut bar, &clear);
        assert_eq!(bar, clear);
    }
}
