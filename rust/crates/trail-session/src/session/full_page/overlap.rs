//! A join replaces the bottom of the previous image with the new frame below a verified
//! seam. This keeps the first header and last footer, even for bars drawn over the list.

use super::unreliable;
use image::RgbaImage;
use std::collections::HashMap;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

const MAX_PIXELS: u64 = 40_000_000;
const MAX_HEIGHT: u32 = 32_768;

pub(super) struct Frame {
    pub image: RgbaImage,
    pub rows: Vec<Row>,
}

#[derive(Clone, Copy, Eq, PartialEq, Hash)]
pub(super) struct Row {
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

    fn new(image: RgbaImage) -> Self {
        // Ignore the transient scroll indicator along either edge when locating content.
        let margin = image.width() as usize / 40;
        let rows = image
            .rows()
            .map(|row| {
                let mut fingerprint = 0u64;
                let mut textured = false;
                let mut previous = None;
                for pixel in row.skip(margin).take(image.width() as usize - 2 * margin).step_by(4) {
                    let colour = u32::from_le_bytes(pixel.0);
                    textured |= previous.is_some_and(|last| last != colour);
                    fingerprint = fingerprint.wrapping_mul(16_777_619) ^ u64::from(colour);
                    previous = Some(colour);
                }
                Row { fingerprint, textured }
            })
            .collect();
        Self { image, rows }
    }

    pub fn matches(&self, rows: &[Row]) -> bool {
        self.rows.len() == rows.len() && self.rows.iter().zip(rows).filter(|(a, b)| a != b).count() <= rows.len() / 200
    }

    /// Vote only with distinctive, moving rows. Uniform backgrounds and separators repeated
    /// down a list cannot distinguish the right offset from one a whole item away.
    pub fn motion(&self, next: &Self) -> TrailResult<Option<Motion>> {
        if self.image.dimensions() != next.image.dimensions() {
            return Err(unreliable());
        }
        if self.matches(&next.rows) {
            return Ok(None);
        }
        let height = self.rows.len();
        let mut positions = HashMap::with_capacity(height);
        for (y, row) in self.rows.iter().enumerate() {
            if row.textured && *row != next.rows[y] {
                positions.entry(row).and_modify(|position| *position = None).or_insert(Some(y));
            }
        }
        let mut votes = vec![0usize; height];
        for (y, row) in next.rows.iter().enumerate() {
            if let Some(&Some(old)) = positions.get(row)
                && old > y
            {
                votes[old - y] += 1;
            }
        }
        let Some((shift, &score)) = votes.iter().enumerate().max_by_key(|(_, count)| **count) else {
            return Err(unreliable());
        };
        if score < 6 || votes.iter().enumerate().any(|(other, &count)| other != shift && count * 2 >= score) {
            return Err(unreliable());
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
        let Some((length, seam)) = best else {
            return Err(unreliable());
        };
        if length < (height / 32).max(8) {
            return Err(unreliable());
        }
        Ok(Some(Motion { distance: shift as u32, seam: seam as u32 }))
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
