//! A join replaces the bottom of the previous image with the new frame below a verified
//! seam. This keeps the first header and last footer, even for bars drawn over the list.

use super::unreliable;
use image::RgbaImage;
use std::collections::HashMap;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

const MAX_PIXELS: u64 = 40_000_000;
const MAX_HEIGHT: u32 = 32_768;

#[derive(Clone)]
pub(super) struct Frame {
    pub image: RgbaImage,
    rows: Vec<Row>,
}

#[derive(Clone, Copy, Eq, PartialEq, Hash)]
struct Row {
    fingerprint: u64,
    textured: bool,
}

#[derive(Debug, Eq, PartialEq, Clone, Copy)]
pub(super) struct Motion {
    pub distance: u32,
    seam: u32,
}

impl Frame {
    pub fn decode(bytes: &[u8]) -> TrailResult<Self> {
        let image = image::load_from_memory_with_format(bytes, image::ImageFormat::Png)
            .map_err(|_| TrailError::new(TrailErrorCode::ProtocolMismatch, "The screen image isn’t a readable PNG."))?;
        Ok(Self::new(image.into_rgba8()))
    }

    pub(super) fn new(image: RgbaImage) -> Self {
        // Ignore the transient scroll indicator along either edge when locating content.
        let margin = image.width() as usize / 40;
        let width = image.width() as usize;
        // Rounded cards have identical top and bottom corners even when the rows
        // inside them are unrelated. Keep the margins in the hash, but require
        // detail in the interior for a row to vote or establish the seam.
        let rows = image
            .as_raw()
            .chunks_exact((width * 4).max(1))
            .map(|row| {
                let mut fingerprint = 0u64;
                let mut textured = false;
                let mut previous = None;
                for x in (margin..width - margin).step_by(4) {
                    let colour = u32::from_le_bytes(row[x * 4..x * 4 + 4].try_into().unwrap());
                    textured |= x > width / 8 && x < width - width / 8 && previous.is_some_and(|last| last != colour);
                    fingerprint = fingerprint.wrapping_mul(16_777_619) ^ u64::from(colour);
                    previous = Some(colour);
                }
                Row { fingerprint, textured }
            })
            .collect();
        Self { image, rows }
    }

    /// A bounce can repaint a translucent bar with small rounding differences. The clock
    /// can also tick while scrolling. Only a stationary frame gets this allowance: votes
    /// and the entire band around a join still require identical fingerprints.
    pub fn matches(&self, other: &Self) -> bool {
        self.matches_in(other, 0..self.rows.len())
    }

    pub fn matches_in(&self, other: &Self, rows: std::ops::Range<usize>) -> bool {
        if rows.is_empty() || rows.end > self.rows.len() || self.image.dimensions() != other.image.dimensions() {
            return false;
        }
        let width = self.image.width();
        let margin = width / 40;
        // At most one eighth of the samples in a row may differ, even in the status bar.
        let max_differences = width / 32;
        let allowed_rows = rows.len() / 200;
        let mut changed = 0;
        for y in rows {
            if self.rows[y] == other.rows[y] {
                continue;
            }
            let in_status_bar = y < self.rows.len() / 20;
            let mut differences = 0;
            for x in (margin..width - margin).step_by(4) {
                let left = self.image.get_pixel(x, y as u32);
                let right = other.image.get_pixel(x, y as u32);
                if left == right {
                    continue;
                }
                differences += 1;
                let rounding = left.0.iter().zip(right.0).all(|(l, r)| l.abs_diff(r) <= 2);
                if differences > max_differences || !(in_status_bar || rounding) {
                    changed += 1;
                    if changed > allowed_rows {
                        return false;
                    }
                    break;
                }
            }
        }
        true
    }

    /// Vote only with distinctive, moving rows. Uniform backgrounds and separators repeated
    /// down a list cannot distinguish the right offset from one a whole item away.
    pub fn motion(&self, next: &Self) -> TrailResult<Option<Motion>> {
        if self.image.dimensions() != next.image.dimensions() {
            return Err(unreliable());
        }
        if self.matches(next) {
            return Ok(None);
        }
        self.overlap(next).map(Some).ok_or_else(unreliable)
    }

    /// No candidate is kept unless its rows establish a unique forward shift.
    pub(super) fn overlap(&self, next: &Self) -> Option<Motion> {
        self.overlap_at(next, None)
    }

    pub(super) fn overlap_at(&self, next: &Self, expected: Option<usize>) -> Option<Motion> {
        if self.image.dimensions() != next.image.dimensions() {
            return None;
        }
        let height = self.rows.len();
        let mut votes = vec![0usize; height];
        if let Some(distance) = expected {
            // The same field can be painted several times (one per section). Two
            // independently identified controls establish its travel, so count
            // repeated pixels only near that measured shift. Adjacent candidates
            // still compete, and the unbroken seam below remains mandatory.
            let tolerance = (height / 200).max(1);
            let min = distance.saturating_sub(tolerance).max(1);
            let max = distance.saturating_add(tolerance).min(height.saturating_sub(1));
            for (shift, count) in votes.iter_mut().enumerate().take(max + 1).skip(min) {
                *count = (0..height - shift)
                    .filter(|&y| {
                        next.rows[y].textured && self.rows[y] != next.rows[y] && self.rows[y + shift] == next.rows[y]
                    })
                    .count();
            }
        } else {
            let mut positions = HashMap::with_capacity(height);
            for (y, row) in self.rows.iter().enumerate() {
                if row.textured && *row != next.rows[y] {
                    positions.entry(row).and_modify(|position| *position = None).or_insert(Some(y));
                }
            }
            for (y, row) in next.rows.iter().enumerate() {
                if let Some(&Some(old)) = positions.get(row)
                    && old > y
                {
                    votes[old - y] += 1;
                }
            }
        }
        let (shift, &score) = votes.iter().enumerate().max_by_key(|(_, count)| **count)?;
        if score < 6 || votes.iter().enumerate().any(|(other, &count)| other != shift && count * 2 >= score) {
            return None;
        }
        // The seam must be inside an unbroken band of matching pixels, with moving
        // detail on both sides. A static toolbar or a large empty area proves nothing.
        let mut first = None;
        let mut best = None;
        for y in 0..height - shift {
            if self.rows[y + shift] != next.rows[y] {
                first = None;
            } else if self.rows[y] != next.rows[y] && next.rows[y].textured {
                let start = *first.get_or_insert(y);
                if best.is_none_or(|(length, _)| y - start > length) {
                    best = Some((y - start, (y + start) / 2));
                }
            }
        }
        let (length, seam) = best?;
        if length < (height / 32).max(8) {
            return None;
        }
        Some(Motion { distance: shift as u32, seam: seam as u32 })
    }
}

impl Motion {
    pub fn append(self, output: &mut RgbaImage, next: &RgbaImage) -> bool {
        let height = output.height().saturating_add(self.distance);
        if height > MAX_HEIGHT || u64::from(height) * u64::from(output.width()) > MAX_PIXELS {
            return false;
        }
        let width = output.width();
        let split = self.seam as usize * width as usize * 4;
        let mut bytes = std::mem::take(output).into_raw();
        bytes.truncate(bytes.len() - (next.len() - split) + self.distance as usize * width as usize * 4);
        bytes.extend_from_slice(&next.as_raw()[split..]);
        *output = RgbaImage::from_raw(width, height, bytes).expect("the seam adds exactly the measured rows");
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn page(offset: u32) -> RgbaImage {
        RgbaImage::from_fn(48, 120, |x, y| {
            let value = match y {
                0..16 => 240,
                106.. => 241,
                _ => (offset + y) as u8,
            };
            Rgba([value, x as u8, 0, 255])
        })
    }

    #[test]
    fn a_translucent_bar_redrawn_after_bouncing_has_not_scrolled() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        // The same strip of the navigation bar before and after pulling down at the top on iOS.
        let before = Frame::decode(include_bytes!("bar-start.png")).unwrap();
        let after = Frame::decode(include_bytes!("bar-end.png")).unwrap();
        assert_ne!(before.image, after.image);
        assert_eq!(before.motion(&after).unwrap(), None);
    }

    #[test]
    fn a_clock_tick_does_not_move_the_list_but_a_changed_row_is_not_a_boundary() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let before = Frame::new(page(0));
        let mut after = page(0);
        for y in 1..5 {
            after.put_pixel(5, y, Rgba([10, 10, 10, 255]));
        }
        assert_eq!(before.motion(&Frame::new(after.clone())).unwrap(), None);
        for y in 55..60 {
            after.put_pixel(5, y, Rgba([10, 10, 10, 255]));
        }
        assert_eq!(before.motion(&Frame::new(after)).unwrap_err().code, TrailErrorCode::ObservationStale);
    }

    #[test]
    fn fixed_bars_appear_once_and_the_short_last_step_loses_no_rows() {
        let mut output = page(0);
        let mut frame = Frame::new(output.clone());
        for offset in [42, 84, 91] {
            let next = Frame::new(page(offset));
            let motion = frame.motion(&next).unwrap().unwrap();
            assert!(motion.append(&mut output, &next.image));
            frame = next;
        }
        let expected = RgbaImage::from_fn(48, 211, |x, y| {
            let value = match y {
                0..16 => 240,
                197.. => 241,
                _ => y as u8,
            };
            Rgba([value, x as u8, 0, 255])
        });
        assert_eq!(output, expected);
    }

    #[test]
    fn identical_frames_stop_and_unrelated_or_rotated_frames_fail() {
        let start = Frame::new(page(0));
        assert_eq!(start.motion(&start).unwrap(), None);
        for frame in [page(110), RgbaImage::new(120, 48)] {
            assert_eq!(start.motion(&Frame::new(frame)).unwrap_err().code, TrailErrorCode::ObservationStale);
        }
    }

    #[test]
    fn a_matching_card_border_alone_cannot_join_different_rows() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let card = |start: u32| {
            Frame::new(RgbaImage::from_fn(240, 180, |x, y| {
                let border = !(20..220).contains(&x) && (start..start + 48).contains(&y);
                Rgba([if border { (y - start) as u8 } else { 255 }, 0, 0, 255])
            }))
        };
        assert!(card(98).motion(&card(26)).is_err());
    }

    #[test]
    fn repeated_sections_need_a_stable_position_and_an_exact_seam() {
        let first = Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([y as u8, x as u8, 0, 255])));
        let last = Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([(65 + y % 55) as u8, x as u8, 0, 255])));
        assert!(first.overlap(&last).is_none());
        assert!(first.overlap_at(&last, Some(37)).is_none());
        let duplicated = Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([(y % 55) as u8, x as u8, 0, 255])));
        assert!(duplicated.overlap(&last).is_none());
        let repeated = Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([((y + 65) % 55) as u8, x as u8, 0, 255])));
        assert!(duplicated.overlap(&repeated).is_none());
        assert_eq!(duplicated.overlap_at(&repeated, Some(65)).unwrap().distance, 65);
        assert_eq!(first.overlap_at(&last, Some(65)).unwrap().distance, 65);
    }

    #[test]
    fn a_repeated_pattern_cannot_establish_unique_motion() {
        let patterned =
            |offset| Frame::new(RgbaImage::from_fn(48, 120, |x, y| Rgba([((y + offset) % 12) as u8, x as u8, 0, 255])));
        assert_eq!(patterned(0u32).motion(&patterned(4u32)).unwrap_err().code, TrailErrorCode::ObservationStale);
    }

    #[test]
    fn the_size_limit_keeps_the_last_complete_frame() {
        let mut output = RgbaImage::new(1, MAX_HEIGHT);
        let original = output.clone();
        assert!(!Motion { distance: 1, seam: 1 }.append(&mut output, &page(0)));
        assert_eq!(output, original);
    }
}
