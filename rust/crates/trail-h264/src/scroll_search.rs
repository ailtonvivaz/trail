//! What keeps OpenH264's search for scrolling short in a file's pictures.
//!
//! For what a screen shows, the library looks for scrolling in nine regions of each picture,
//! starting in each from a line with some detail. A region without one, such as the background
//! around a framed device, is read whole, a pixel at a time: a third of the time the picture takes.
//! Two pixels of its middle line, one level away from the others, are detail enough. Nobody sees
//! them: it is less than what encoding rounds off, and the file comes out the same. They move from
//! a picture to the next, so the line is never found where it was: that would turn on a slower
//! search of the whole picture.

use std::ops::Range;

/// A line with fewer changes from a pixel to the next has no detail for the library.
const CHANGES: usize = 3;

struct Region {
    columns: Range<usize>,
    rows: Range<usize>,
    middle: usize,
}

/// The library's nine regions, in a picture whose sides it rounds up to whole blocks.
fn regions(width: usize, height: usize) -> impl Iterator<Item = Region> {
    let (across, along) = (width.next_multiple_of(16), height.next_multiple_of(16));
    let border = along / 16;
    let third = across.saturating_sub(2 * border) / 3;
    (0..9).map(move |index| {
        let left = border + index % 3 * third + third / 4;
        // The first ones start above the picture.
        let (above, down) = (along * 7 / 48, index / 3 * (along * 5 / 24));
        let length = along * 7 / 8;
        Region {
            columns: left..left + third / 2,
            rows: down.saturating_sub(above)..(down + length - above).min(height),
            middle: down + length / 2 - above,
        }
    })
}

/// Marks the regions of `luma` without detail. `turn` changes with every picture.
pub(crate) fn shorten(luma: &mut [u8], width: usize, height: usize, turn: usize) {
    let flat = |region: &Region| {
        let plain = |row: usize| is_plain(&luma[row * width..][region.columns.clone()]);
        let inside = region.columns.len() >= 16 && region.columns.end <= width && region.middle < height;
        // Where there is detail, the middle line usually has some.
        inside && plain(region.middle) && region.rows.clone().all(plain)
    };
    // They overlap: all are looked at before any is marked.
    let found: Vec<Region> = regions(width, height).filter(flat).collect();
    for Region { columns, middle, .. } in found {
        let quarter = columns.len() / 4;
        for dot in [quarter, quarter * 2] {
            let pixel = &mut luma[middle * width + columns.start + dot + turn % quarter];
            *pixel = if *pixel < 128 { *pixel + 1 } else { *pixel - 1 };
        }
    }
}

/// Whether the library finds no detail in `line`.
fn is_plain(line: &[u8]) -> bool {
    let first = line[0];
    line.iter().fold(0, |all, pixel| all | (pixel ^ first)) == 0
        || line.iter().zip(&line[1..]).filter(|(pixel, next)| pixel != next).count() < CHANGES
}

#[cfg(test)]
mod tests {
    use trail_android_stream::H264EncoderConfiguration;

    use super::*;
    use crate::open_h264::OpenH264Engine;

    const SIDE: usize = 384;

    /// A flat background with a panel in the middle, whose lines move up with each picture.
    fn picture(index: usize) -> Vec<u8> {
        let mut planes = vec![128; SIDE * SIDE * 3 / 2];
        for (at, pixel) in planes[..SIDE * SIDE].iter_mut().enumerate() {
            let (x, y) = (at % SIDE, at / SIDE + index * 6);
            *pixel = if (140..244).contains(&x) { (x * 7 % 60 + y % 40 * 4) as u8 } else { 200 };
        }
        planes
    }

    fn marked(luma: &[u8], from: &[u8]) -> Vec<usize> {
        (0..luma.len()).filter(|&at| luma[at] != from[at]).collect()
    }

    #[test]
    fn only_regions_without_detail_are_marked_and_never_twice_in_the_same_place() {
        let drawn = &picture(0)[..SIDE * SIDE];
        let [first, second] = [0, 1].map(|turn| {
            let mut luma = drawn.to_vec();
            shorten(&mut luma, SIDE, SIDE, turn);
            assert!(luma.iter().zip(drawn).all(|(now, before)| now.abs_diff(*before) <= 1));
            marked(&luma, drawn)
        });

        // Two pixels in each of the three regions on the left and the three on the right.
        assert_eq!((first.len(), second.len()), (12, 12));
        assert!(first.iter().all(|at| !(140..244).contains(&(at % SIDE)) && !second.contains(at)));

        let mut small = vec![200; 48 * 32];
        shorten(&mut small, 48, 32, 0);
        assert!(small.iter().all(|pixel| *pixel == 200), "a region this small is read at once");
    }

    #[test]
    fn the_marks_do_not_change_what_is_encoded() {
        let encoded = |marks: bool| {
            let mut engine = OpenH264Engine::open(&H264EncoderConfiguration {
                target_frame_rate: 60,
                average_bit_rate: 2_000_000,
                maximum_key_frame_interval: 240,
            })
            .unwrap();
            let mut all = Vec::new();
            for index in 0..8 {
                let mut planes = picture(index);
                if marks {
                    shorten(&mut planes[..SIDE * SIDE], SIDE, SIDE, index);
                }
                engine.encode_planes(&planes, (SIDE, SIDE), index as u64 * 2, false, &mut all).unwrap();
            }
            all
        };
        assert!(encoded(true) == encoded(false));
    }
}
