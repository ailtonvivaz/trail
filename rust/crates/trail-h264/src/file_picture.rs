//! A file's pictures as its encoder takes them. One is kept from a picture to the next, so only
//! what changed is converted again.

use std::ops::Range;

use crate::color::{Chroma, Order, Planes, Source, convert};

/// A picture in 4:2:0: its three planes one after the other.
#[derive(Default)]
pub struct FilePicture {
    pub(crate) planes: Vec<u8>,
    pub(crate) width: usize,
    pub(crate) height: usize,
}

impl Clone for FilePicture {
    fn clone(&self) -> Self {
        Self { planes: self.planes.clone(), ..*self }
    }

    /// Keeps the memory it has.
    fn clone_from(&mut self, source: &Self) {
        self.planes.clone_from(&source.planes);
        (self.width, self.height) = (source.width, source.height);
    }
}

impl FilePicture {
    /// Both sides are even.
    pub fn new(width: usize, height: usize) -> Self {
        Self { planes: vec![0; width * height * 3 / 2], width, height }
    }

    /// Takes the pixels at `columns` and `rows` from `rgba`, a picture of this size with its rows
    /// top-down and back to back. Opacity is not looked at.
    pub fn paint(&mut self, rgba: &[u8], columns: Range<usize>, rows: Range<usize>) {
        // Two columns and two rows share their chroma.
        let whole = |range: Range<usize>, end: usize| range.start & !1..range.end.min(end).next_multiple_of(2);
        let (columns, rows) = (whole(columns, self.width), whole(rows, self.height));
        if columns.is_empty() || rows.is_empty() {
            return;
        }
        let stride = self.width * 4;
        let source = Source {
            bytes: &rgba[rows.start * stride + columns.start * 4..],
            order: Order::Rgba,
            stride,
            width: columns.len(),
            height: rows.len(),
        };
        let (luma, chroma) = self.planes.split_at_mut(self.width * self.height);
        let (cb, cr) = chroma.split_at_mut(self.width * self.height / 4);
        let first = rows.start / 2 * (self.width / 2) + columns.start / 2;
        let mut planes = Planes {
            luma: &mut luma[rows.start * self.width + columns.start..],
            luma_stride: self.width,
            chroma: Chroma::Planar { cb: &mut cb[first..], cr: &mut cr[first..], stride: self.width / 2 },
            width: columns.len(),
            height: rows.len(),
        };
        convert(source, &mut planes);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn painting_a_part_is_the_same_as_painting_it_all() {
        let (width, height) = (24, 10);
        let noise = |seed: usize| -> Vec<u8> {
            (0..width * height * 4).map(|index| (((index + seed) * 2_654_435_761) >> 7) as u8).collect()
        };
        let (before, mut now) = (noise(0), noise(5));
        // Only what is inside changes from one to the other.
        let (columns, rows) = (5..18, 3..8);
        for (index, pixel) in now.chunks_exact_mut(4).enumerate() {
            if !(columns.contains(&(index % width)) && rows.contains(&(index / width))) {
                pixel.copy_from_slice(&before[index * 4..][..4]);
            }
        }
        let mut whole = FilePicture::new(width, height);
        whole.paint(&now, 0..width, 0..height);

        let mut part = FilePicture::new(width, height);
        part.paint(&before, 0..width, 0..height);
        part.paint(&now, columns, rows);

        assert_eq!(part.planes, whole.planes);
        part.paint(&now, 30..40, 0..height);
        assert_eq!(part.planes, whole.planes, "outside the picture there is nothing to paint");
    }
}
