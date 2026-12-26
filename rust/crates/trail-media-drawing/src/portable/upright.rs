//! Pictures drawn upright or by quarter turns, not flipped: nearly all a video needs, thousands of
//! times. Copying them and changing their size directly takes a small part of the time the general
//! drawing does.

use std::borrow::Cow;

use tiny_skia::Pixmap;

use crate::geometry::CGAffineTransform;

/// Weights add up to this.
const ONE: u32 = 1 << 14;
/// How much finer than a byte the picture is kept between its two passes.
const EXTRA: u32 = 6;
/// A picture this close to its own size, in pixels, is drawn at its own size.
const SLACK: u32 = 3;

/// How many quarter turns clockwise `placement` gives; `None` when it does something else.
fn quarter_turns(placement: CGAffineTransform) -> Option<usize> {
    let CGAffineTransform { a, b, c, d, .. } = placement;
    let none = |value: f64| value.abs() < 1e-9;
    match () {
        () if none(b) && none(c) && a > 0.0 && d > 0.0 => Some(0),
        () if none(a) && none(d) && b > 0.0 && c < 0.0 => Some(1),
        () if none(b) && none(c) && a < 0.0 && d < 0.0 => Some(2),
        () if none(a) && none(d) && b < 0.0 && c > 0.0 => Some(3),
        () => None,
    }
}

/// `source` after `turns` quarter turns clockwise.
fn turned(source: &Pixmap, turns: usize) -> Option<Pixmap> {
    /// Pixels go in squares this wide, so what is read together stays close.
    const SQUARE: usize = 32;
    let (width, height) = (source.width() as usize, source.height() as usize);
    let (across, down) = if turns % 2 == 1 { (height, width) } else { (width, height) };
    let mut result = Pixmap::new(across as u32, down as u32)?;
    let (from, to) = (source.pixels(), result.pixels_mut());
    for top in (0..down).step_by(SQUARE) {
        for left in (0..across).step_by(SQUARE) {
            for y in top..(top + SQUARE).min(down) {
                let row = &mut to[y * across..][left..(left + SQUARE).min(across)];
                for (x, pixel) in (left..).zip(row) {
                    *pixel = from[match turns {
                        1 => (height - 1 - x) * width + y,
                        2 => (height - 1 - y) * width + (width - 1 - x),
                        3 => x * width + (width - 1 - y),
                        _ => y * width + x,
                    }];
                }
            }
        }
    }
    Some(result)
}

/// `source` and `placement` with the turn already in the pixels. `None` when it is not by quarter
/// turns.
fn untangled(source: &Pixmap, placement: CGAffineTransform) -> Option<(Cow<'_, Pixmap>, CGAffineTransform)> {
    let turns = quarter_turns(placement)?;
    if turns == 0 {
        return Some((Cow::Borrowed(source), placement));
    }
    let CGAffineTransform { a, b, c, d, tx, ty } = placement;
    let (width, height) = (f64::from(source.width()), f64::from(source.height()));
    let upright = CGAffineTransform {
        a: a.abs().max(c.abs()),
        b: 0.0,
        c: 0.0,
        d: d.abs().max(b.abs()),
        tx: tx + (a * width).min(0.0) + (c * height).min(0.0),
        ty: ty + (b * width).min(0.0) + (d * height).min(0.0),
    };
    Some((Cow::Owned(turned(source, turns)?), upright))
}

/// Draws `source` over `target` through `placement`. False when it goes neither upright nor by
/// quarter turns: nothing is drawn.
pub(super) fn draw(target: &mut Pixmap, source: &Pixmap, placement: CGAffineTransform) -> bool {
    let Some((source, placement)) = untangled(source, placement) else { return false };
    let CGAffineTransform { a, d, tx, ty, .. } = placement;
    let near = |value: f64, whole: f64| (value - whole).abs() < 1e-4;
    let (width, height) = (f64::from(source.width()), f64::from(source.height()));
    if near(a * width, width) && near(d * height, height) && near(tx, tx.round()) && near(ty, ty.round()) {
        copy(target, &source, tx.round() as i64, ty.round() as i64);
        return true;
    }
    let across = Axis::new(source.width(), a, tx, target.width());
    let along = Axis::new(source.height(), d, ty, target.height());
    if let Some(resized) = resized(&source, &across, &along) {
        copy(target, &resized, across.start as i64, along.start as i64);
    }
    true
}

/// A picture on whole pixels of another.
pub(super) struct Placed<'a> {
    pixels: Cow<'a, Pixmap>,
    left: i64,
    top: i64,
}

/// `source` on the whole pixels nearest to where `placement` takes it. Within a few pixels of its
/// own size it keeps it, and all its sharpness. `None` when it goes neither upright nor by quarter
/// turns.
pub(super) fn on_whole_pixels(source: &Pixmap, placement: CGAffineTransform) -> Option<Placed<'_>> {
    let (source, CGAffineTransform { a, d, tx, ty, .. }) = untangled(source, placement)?;
    let (width, height) = (f64::from(source.width()) * a, f64::from(source.height()) * d);
    let mut size = (width.round().max(1.0) as u32, height.round().max(1.0) as u32);
    let same = size.0.abs_diff(source.width()) <= SLACK && size.1.abs_diff(source.height()) <= SLACK;
    let pixels = if same {
        size = (source.width(), source.height());
        source
    } else {
        let across = Axis::new(source.width(), f64::from(size.0) / f64::from(source.width()), 0.0, size.0);
        let along = Axis::new(source.height(), f64::from(size.1) / f64::from(source.height()), 0.0, size.1);
        Cow::Owned(resized(&source, &across, &along)?)
    };
    let left = (tx + (width - f64::from(size.0)) / 2.0).round() as i64;
    let top = (ty + (height - f64::from(size.1)) / 2.0).round() as i64;
    Some(Placed { pixels, left, top })
}

impl<'a> Placed<'a> {
    pub(super) fn at(pixels: &'a Pixmap, left: i64, top: i64) -> Self {
        Self { pixels: Cow::Borrowed(pixels), left, top }
    }

    pub(super) fn is_opaque(&self) -> bool {
        self.pixels.pixels().iter().fold(255, |all, pixel| all & pixel.alpha()) == 255
    }

    /// Fills `to` with the pixels of `row` from `column` on. Past an edge, the edge goes on.
    pub(super) fn copy_row(&self, row: usize, column: usize, to: &mut [u8]) {
        let (width, height) = (i64::from(self.pixels.width()), i64::from(self.pixels.height()));
        let y = (row as i64 - self.top).clamp(0, height - 1) as usize;
        let from = &self.pixels.data()[y * width as usize * 4..][..width as usize * 4];
        let start = column as i64 - self.left;
        let length = (to.len() / 4) as i64;
        let before = (-start).clamp(0, length);
        let inside = (width - start.max(0)).clamp(0, length - before);
        let (edge, rest) = to.split_at_mut(before as usize * 4);
        let (middle, after) = rest.split_at_mut(inside as usize * 4);
        edge.chunks_exact_mut(4).for_each(|pixel| pixel.copy_from_slice(&from[..4]));
        middle.copy_from_slice(&from[start.clamp(0, width) as usize * 4..][..middle.len()]);
        after.chunks_exact_mut(4).for_each(|pixel| pixel.copy_from_slice(&from[from.len() - 4..]));
    }
}

/// `source` over `target`, of the same size.
pub(super) fn lay(target: &mut Pixmap, source: &Pixmap) {
    copy(target, source, 0, 0);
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
    /// The first source of each pixel, for `taps` of them.
    first: Vec<usize>,
    taps: usize,
    /// `taps` for each pixel.
    weights: Vec<u16>,
}

impl Axis {
    fn new(length: u32, scale: f64, offset: f64, limit: u32) -> Self {
        let end = offset + f64::from(length) * scale;
        let start = offset.floor().clamp(0.0, f64::from(limit));
        let stop = end.ceil().clamp(start, f64::from(limit));
        let reach = (1.0 / scale).max(1.0);
        let last = f64::from(length) - 1.0;
        let sources: Vec<(usize, Vec<u16>)> = (start as u32..stop as u32)
            .map(|pixel| {
                let left = f64::from(pixel);
                // A pixel the picture covers in part shows it in part.
                let covered = ((left + 1.0).min(end) - left.max(offset)).clamp(0.0, 1.0);
                let center = (left + 0.5 - offset) / scale;
                // The sources less than `reach` away; the nearest one past an edge.
                let from = ((center - reach - 0.5).floor() + 1.0).clamp(0.0, last) as usize;
                let to = ((center + reach - 0.5).ceil() - 1.0).clamp(from as f64, last) as usize;
                let share = |index: usize| (1.0 - (index as f64 + 0.5 - center).abs() / reach).max(0.0);
                let total: f64 = (from..=to).map(share).sum();
                let whole = (covered * f64::from(ONE)).round();
                let (mut given, mut sum) = (0.0, 0.0);
                let weights = (from..=to).map(|index| {
                    // Rounded so that they add up to exactly the whole.
                    sum += if total > 0.0 { share(index) / total } else { 1.0 / (to - from + 1) as f64 };
                    let next = (sum * whole).round();
                    let weight = next - given;
                    given = next;
                    weight as u16
                });
                (from, weights.collect())
            })
            .collect();
        let taps = sources.iter().map(|(_, weights)| weights.len()).max().unwrap_or(1);
        let mut first = Vec::with_capacity(sources.len());
        let mut weights = Vec::with_capacity(sources.len() * taps);
        for (from, own) in sources {
            // Those with fewer sources start earlier when the picture ends too soon.
            let earlier = (from + taps).saturating_sub(length as usize);
            first.push(from - earlier);
            weights.extend(std::iter::repeat_n(0, earlier));
            weights.extend(&own);
            weights.extend(std::iter::repeat_n(0, taps - earlier - own.len()));
        }
        Self { start: start as u32, first, taps, weights }
    }

    /// Each pixel's first source and its weights.
    fn sources(&self) -> impl Iterator<Item = (usize, &[u16])> {
        self.first.iter().copied().zip(self.weights.chunks_exact(self.taps))
    }
}

/// `row` with its pixels as `across` says, kept `EXTRA` bits finer than a byte.
fn narrow(row: &[u8], across: &Axis, to: &mut [u16]) {
    /// The same number of sources for each pixel, known beforehand, is several times faster.
    fn fixed<const TAPS: usize>(row: &[u8], across: &Axis, to: &mut [u16]) {
        for ((from, weights), pixel) in across.sources().zip(to.chunks_exact_mut(4)) {
            let sources = &row[from * 4..][..TAPS * 4];
            let weights = &weights[..TAPS];
            for (channel, value) in pixel.iter_mut().enumerate() {
                let sum: u32 =
                    (0..TAPS).map(|tap| u32::from(sources[tap * 4 + channel]) * u32::from(weights[tap])).sum();
                *value = (sum >> (14 - EXTRA)) as u16;
            }
        }
    }
    match across.taps {
        1 => fixed::<1>(row, across, to),
        2 => fixed::<2>(row, across, to),
        3 => fixed::<3>(row, across, to),
        4 => fixed::<4>(row, across, to),
        _ => {
            for ((from, weights), pixel) in across.sources().zip(to.chunks_exact_mut(4)) {
                let mut sums = [0u32; 4];
                for (source, &weight) in row[from * 4..].chunks_exact(4).zip(weights) {
                    for (sum, &channel) in sums.iter_mut().zip(source) {
                        *sum += u32::from(channel) * u32::from(weight);
                    }
                }
                for (value, sum) in pixel.iter_mut().zip(sums) {
                    *value = (sum >> (14 - EXTRA)) as u16;
                }
            }
        }
    }
}

fn resized(source: &Pixmap, across: &Axis, along: &Axis) -> Option<Pixmap> {
    let mut result = Pixmap::new(across.first.len() as u32, along.first.len() as u32)?;
    let (stride, row_length) = (source.width() as usize * 4, across.first.len() * 4);
    let first = along.first.iter().copied().min()?;
    let last = along.first.iter().copied().max()? + along.taps;
    let mut narrowed = vec![0u16; row_length * (last - first)];
    for (row, to) in source.data().chunks_exact(stride).skip(first).zip(narrowed.chunks_exact_mut(row_length)) {
        narrow(row, across, to);
    }
    let mut sums = vec![0u32; row_length];
    for ((from, weights), row) in along.sources().zip(result.data_mut().chunks_exact_mut(row_length)) {
        sums.fill(1 << (13 + EXTRA));
        let rows = narrowed.chunks_exact(row_length).skip(from - first);
        for (narrow, &weight) in rows.zip(weights).filter(|(_, weight)| **weight > 0) {
            for (sum, &channel) in sums.iter_mut().zip(narrow) {
                *sum += u32::from(channel) * u32::from(weight);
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

    /// Pixels whose red says which they are, row after row.
    fn numbered(width: u32, height: u32) -> Pixmap {
        let mut pixels = filled(width, height, Color::BLACK);
        for (index, pixel) in pixels.data_mut().chunks_exact_mut(4).enumerate() {
            pixel[0] = index as u8;
        }
        pixels
    }

    fn reds(target: &Pixmap) -> Vec<u8> {
        target.pixels().iter().map(|pixel| pixel.red()).collect()
    }

    #[test]
    fn a_picture_goes_by_quarter_turns_pixel_by_pixel() {
        // 0 1 2
        // 3 4 5
        let source = numbered(3, 2);
        let turns = [
            ((0.0, 1.0, -1.0, 0.0, 2.0, 0.0), (2, 3), [3, 0, 4, 1, 5, 2]),
            ((-1.0, 0.0, 0.0, -1.0, 3.0, 2.0), (3, 2), [5, 4, 3, 2, 1, 0]),
            ((0.0, -1.0, 1.0, 0.0, 0.0, 3.0), (2, 3), [2, 5, 1, 4, 0, 3]),
        ];
        for ((a, b, c, d, tx, ty), (width, height), expected) in turns {
            let mut target = Pixmap::new(width, height).unwrap();
            assert!(draw(&mut target, &source, CGAffineTransform { a, b, c, d, tx, ty }));
            assert_eq!(reds(&target), expected);
        }
    }

    #[test]
    fn a_flipped_or_slanted_picture_is_left_to_the_general_drawing() {
        let mut target = Pixmap::new(4, 4).unwrap();
        for placement in [
            CGAffineTransform { d: -1.0, ..placed(1.0, 0.0, 4.0) },
            CGAffineTransform { b: 0.1, c: -0.1, ..placed(1.0, 0.0, 0.0) },
        ] {
            assert!(!draw(&mut target, &filled(4, 4, Color::BLACK), placement));
            assert!(on_whole_pixels(&target, placement).is_none());
        }
    }

    #[test]
    fn a_picture_nearly_at_its_size_keeps_its_pixels_and_its_edges_go_on() {
        let source = numbered(8, 6);
        // One pixel wider and two shorter than it is, from between two pixels.
        let placement = CGAffineTransform { a: 9.0 / 8.0, b: 0.0, c: 0.0, d: 4.0 / 6.0, tx: 2.4, ty: 3.0 };
        let placed = on_whole_pixels(&source, placement).unwrap();
        let mut row = [0; 11 * 4];

        placed.copy_row(4, 1, &mut row);
        let red: Vec<u8> = row.chunks_exact(4).map(|pixel| pixel[0]).collect();
        assert_eq!(red, [16, 16, 16, 17, 18, 19, 20, 21, 22, 23, 23]);
        placed.copy_row(20, 3, &mut row[..4]);
        assert_eq!(row[0], 40, "below it, its last row goes on");
        assert!(placed.is_opaque());
    }

    #[test]
    fn a_picture_at_another_size_covers_whole_pixels() {
        let source = filled(40, 40, Color::from_rgba8(200, 100, 50, 255));
        let placed = on_whole_pixels(&source, placed(0.52, 3.3, 3.3)).unwrap();
        let mut row = [0; 23 * 4];
        placed.copy_row(12, 2, &mut row);
        assert!(placed.is_opaque());
        assert!(row.chunks_exact(4).all(|pixel| pixel == [200, 100, 50, 255]));
    }
}
