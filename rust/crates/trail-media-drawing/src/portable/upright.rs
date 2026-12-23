//! Pictures drawn upright, neither turned nor flipped: nearly all a video needs, thousands of
//! times. Copying them and changing their size directly takes a small part of the time the general
//! drawing does.

use tiny_skia::Pixmap;

use crate::geometry::CGAffineTransform;

/// Weights add up to this.
const ONE: u32 = 1 << 14;
/// How much finer than a byte the picture is kept between its two passes.
const EXTRA: u32 = 6;

/// Draws `source` over `target` through `placement`. False when it is not upright: nothing is drawn.
pub(super) fn draw(target: &mut Pixmap, source: &Pixmap, placement: CGAffineTransform) -> bool {
    let CGAffineTransform { a, b, c, d, tx, ty } = placement;
    if b.abs() > 1e-9 || c.abs() > 1e-9 || a <= 0.0 || d <= 0.0 {
        return false;
    }
    let near = |value: f64, whole: f64| (value - whole).abs() < 1e-4;
    let (width, height) = (f64::from(source.width()), f64::from(source.height()));
    if near(a * width, width) && near(d * height, height) && near(tx, tx.round()) && near(ty, ty.round()) {
        copy(target, source, tx.round() as i64, ty.round() as i64);
        return true;
    }
    let across = Axis::new(source.width(), a, tx, target.width());
    let along = Axis::new(source.height(), d, ty, target.height());
    if let Some(resized) = resized(source, &across, &along) {
        copy(target, &resized, across.start as i64, along.start as i64);
    }
    true
}

/// `source` over `target` with its top left corner at `left`, `top`.
fn copy(target: &mut Pixmap, source: &Pixmap, left: i64, top: i64) {
    let (width, height) = (i64::from(target.width()), i64::from(target.height()));
    let (first, last) = (left.max(0), (left + i64::from(source.width())).min(width));
    let (upper, lower) = (top.max(0), (top + i64::from(source.height())).min(height));
    if first >= last || upper >= lower {
        return;
    }
    let length = (last - first) as usize * 4;
    let source_stride = source.width() as usize * 4;
    let source_left = (first - left) as usize * 4;
    let stride = width as usize * 4;
    let rows = target.data_mut().chunks_exact_mut(stride).skip(upper as usize).take((lower - upper) as usize);
    let source_rows = source.data().chunks_exact(source_stride).skip((upper - top) as usize);
    for (row, over) in rows.zip(source_rows) {
        let row = &mut row[first as usize * 4..][..length];
        for (below, over) in row.chunks_exact_mut(4).zip(over[source_left..][..length].chunks_exact(4)) {
            match over[3] {
                255 => below.copy_from_slice(over),
                0 => {}
                alpha => {
                    let rest = u32::from(255 - alpha);
                    for (below, over) in below.iter_mut().zip(over) {
                        // Every channel by the same rule, so none passes the opacity.
                        *below = (u32::from(*over) + (u32::from(*below) * rest + 127) / 255).min(255) as u8;
                    }
                }
            }
        }
    }
}

/// Where the pixels of one side come from: each is the average of those it covers, or lies between
/// two when the picture grows.
struct Axis {
    /// The first pixel of the target that shows.
    start: u32,
    /// For each pixel, the first it is made of and where its weights end.
    pixels: Vec<(usize, usize)>,
    weights: Vec<u32>,
}

impl Axis {
    fn new(length: u32, scale: f64, offset: f64, limit: u32) -> Self {
        let end = offset + f64::from(length) * scale;
        let start = offset.floor().clamp(0.0, f64::from(limit));
        let stop = end.ceil().clamp(start, f64::from(limit));
        let reach = (1.0 / scale).max(1.0);
        let (mut pixels, mut weights) = (Vec::new(), Vec::new());
        for pixel in start as u32..stop as u32 {
            let left = f64::from(pixel);
            // A pixel the picture covers in part shows it in part.
            let covered = ((left + 1.0).min(end) - left.max(offset)).clamp(0.0, 1.0);
            let center = (left + 0.5 - offset) / scale;
            let last = f64::from(length) - 1.0;
            let from = (center - reach).floor().clamp(0.0, last) as usize;
            let to = (center + reach).ceil().clamp(0.0, last) as usize;
            let share = |index: usize| (1.0 - (index as f64 + 0.5 - center).abs() / reach).max(0.0);
            let total: f64 = (from..=to).map(share).sum();
            let whole = (covered * f64::from(ONE)).round();
            let begin = weights.len();
            let mut given = 0.0;
            let mut sum = 0.0;
            for index in from..=to {
                // Rounded so that they add up to exactly the whole.
                sum += if total > 0.0 { share(index) / total } else { 1.0 / (to - from + 1) as f64 };
                let next = (sum * whole).round();
                weights.push((next - given) as u32);
                given = next;
            }
            debug_assert!(weights.len() > begin);
            pixels.push((from, weights.len()));
        }
        Self { start: start as u32, pixels, weights }
    }

    /// Each pixel's first source and its weights.
    fn sources(&self) -> impl Iterator<Item = (usize, &[u32])> {
        let starts = std::iter::once(0).chain(self.pixels.iter().map(|(_, end)| *end));
        self.pixels.iter().zip(starts).map(|(&(from, end), start)| (from, &self.weights[start..end]))
    }
}

fn resized(source: &Pixmap, across: &Axis, along: &Axis) -> Option<Pixmap> {
    let (width, height) = (across.pixels.len(), along.pixels.len());
    let mut result = Pixmap::new(width as u32, height as u32)?;
    let stride = source.width() as usize * 4;
    let row_length = width * 4;
    let first = along.sources().map(|(from, _)| from).min()?;
    let last = along.sources().map(|(from, weights)| from + weights.len()).max()?;
    let mut narrowed = vec![0u16; row_length * (last - first)];
    for (row, narrow) in source.data().chunks_exact(stride).skip(first).zip(narrowed.chunks_exact_mut(row_length)) {
        for ((from, weights), pixel) in across.sources().zip(narrow.chunks_exact_mut(4)) {
            let mut sums = [0u32; 4];
            for (source, weight) in row[from * 4..].chunks_exact(4).zip(weights) {
                for (sum, channel) in sums.iter_mut().zip(source) {
                    *sum += u32::from(*channel) * weight;
                }
            }
            for (channel, sum) in pixel.iter_mut().zip(sums) {
                *channel = (sum >> (14 - EXTRA)) as u16;
            }
        }
    }
    let mut sums = vec![0u32; row_length];
    for ((from, weights), row) in along.sources().zip(result.data_mut().chunks_exact_mut(row_length)) {
        sums.fill(1 << (13 + EXTRA));
        let rows = narrowed.chunks_exact(row_length).skip(from - first);
        for (narrow, &weight) in rows.zip(weights) {
            for (sum, channel) in sums.iter_mut().zip(narrow) {
                *sum += u32::from(*channel) * weight;
            }
        }
        for (channel, sum) in row.iter_mut().zip(&sums) {
            *channel = (sum >> (14 + EXTRA)) as u8;
        }
    }
    Some(result)
}

#[cfg(test)]
mod tests {
    use tiny_skia::Color;

    use super::*;

    fn placed(scale: f64, tx: f64, ty: f64) -> CGAffineTransform {
        CGAffineTransform { a: scale, b: 0.0, c: 0.0, d: scale, tx, ty }
    }

    fn filled(width: u32, height: u32, color: Color) -> Pixmap {
        let mut pixels = Pixmap::new(width, height).unwrap();
        pixels.fill(color);
        pixels
    }

    fn alphas(target: &Pixmap, y: u32) -> Vec<u8> {
        (0..target.width()).map(|x| target.pixel(x, y).unwrap().alpha()).collect()
    }

    #[test]
    fn one_color_keeps_its_color_and_its_edges_at_any_size() {
        for (scale, size) in [(0.5, 10), (0.31, 6), (1.0, 20), (1.7, 34)] {
            let mut target = Pixmap::new(40, 40).unwrap();
            assert!(draw(&mut target, &filled(20, 20, Color::from_rgba8(200, 100, 50, 255)), placed(scale, 2.0, 2.0)));
            let inside = target.pixel(2 + size / 2, 2 + size / 2).unwrap();
            assert_eq!((inside.red(), inside.green(), inside.blue(), inside.alpha()), (200, 100, 50, 255), "{scale}");
            let row = alphas(&target, 2 + size / 2);
            assert_eq!((row[1], row[2], row[size as usize + 1]), (0, 255, 255), "{scale}");
        }
    }

    #[test]
    fn half_a_pixel_shows_by_half() {
        let mut target = Pixmap::new(8, 8).unwrap();
        draw(&mut target, &filled(4, 4, Color::BLACK), placed(1.0, 1.5, 1.0));
        assert_eq!(alphas(&target, 2), [0, 128, 255, 255, 255, 128, 0, 0]);
    }

    #[test]
    fn thin_lines_are_averaged_and_never_lost() {
        let mut lines = filled(40, 4, Color::WHITE);
        for (index, pixel) in lines.data_mut().chunks_exact_mut(4).enumerate() {
            if index % 4 == 0 {
                pixel[..3].fill(0);
            }
        }
        let mut target = Pixmap::new(10, 1).unwrap();
        draw(&mut target, &lines, placed(0.25, 0.0, 0.0));
        assert!((1..9).all(|x| target.pixel(x, 0).unwrap().red().abs_diff(191) <= 1));
    }

    #[test]
    fn what_falls_outside_is_left_out_and_opacity_mixes() {
        let mut target = filled(4, 4, Color::WHITE);
        draw(&mut target, &filled(4, 4, Color::from_rgba8(0, 0, 0, 128)), placed(1.0, -2.0, 3.0));
        assert_eq!(target.pixel(0, 3).unwrap().red(), 127);
        assert_eq!((target.pixel(2, 3).unwrap().red(), target.pixel(0, 2).unwrap().red()), (255, 255));
    }

    #[test]
    fn a_turned_or_flipped_picture_is_left_to_the_general_drawing() {
        let mut target = Pixmap::new(4, 4).unwrap();
        let turned = CGAffineTransform { a: 0.0, b: 1.0, c: -1.0, d: 0.0, tx: 4.0, ty: 0.0 };
        assert!(!draw(&mut target, &filled(4, 4, Color::BLACK), turned));
        assert!(!draw(
            &mut target,
            &filled(4, 4, Color::BLACK),
            CGAffineTransform { d: -1.0, ..placed(1.0, 0.0, 4.0) }
        ));
    }
}
