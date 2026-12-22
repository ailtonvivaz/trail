//! Whether two decoded pictures show the same screen. A compressed stream redraws a still screen
//! with small differences (a new keyframe shifts the edge of a glyph), so the comparison tolerates
//! noise that stays low everywhere and rare overall, and nothing more: a blinking cursor, a clock
//! that ticks or one changed glyph differs.

/// The rows of a 32-bit BGRA picture, `bytes_per_row` apart.
#[derive(Debug, Clone, Copy)]
pub struct BgraPicture<'a> {
    pub bytes: &'a [u8],
    pub bytes_per_row: usize,
    pub width: usize,
    pub height: usize,
}

impl BgraPicture<'_> {
    fn row(&self, row: usize) -> Option<&[u8]> {
        let start = row.checked_mul(self.bytes_per_row)?;
        self.bytes.get(start..start.checked_add(self.width.checked_mul(4)?)?)
    }
}

pub struct VideoPictureComparison;

impl VideoPictureComparison {
    /// The largest difference of one color byte that still counts as noise.
    pub const PEAK_NOISE: u8 = 32;
    pub const LONGEST_SIDE: usize = 720;
    /// Bytes compared before the budget is checked again.
    const BLOCK: usize = 16_384;

    /// Pictures of different sizes, or that cannot be read, differ.
    pub fn same(lhs: BgraPicture<'_>, rhs: BgraPicture<'_>) -> bool {
        let (width, height) = (lhs.width, lhs.height);
        if width == 0 || height == 0 || width != rhs.width || height != rhs.height {
            return false;
        }
        if lhs.bytes_per_row < width * 4 || rhs.bytes_per_row < width * 4 {
            return false;
        }
        // The squared differences may add up to one per pixel before the pictures differ: noise
        // spread thin, never a changed region.
        let mut budget = (width * height) as i64;
        for row in 0..height {
            let (Some(left), Some(right)) = (lhs.row(row), rhs.row(row)) else { return false };
            if left == right {
                continue;
            }
            for (left, right) in left.chunks(Self::BLOCK).zip(right.chunks(Self::BLOCK)) {
                let mut peak = 0_u8;
                let mut sum = 0_i64;
                for (&a, &b) in left.iter().zip(right) {
                    let difference = a.abs_diff(b);
                    peak = peak.max(difference);
                    sum += i64::from(difference) * i64::from(difference);
                }
                if peak > Self::PEAK_NOISE {
                    return false;
                }
                budget -= sum;
                if budget < 0 {
                    return false;
                }
            }
        }
        true
    }

    /// The size pictures are compared at: the longest side at most `LONGEST_SIDE`, the proportion
    /// kept. Small enough to compare quickly, large enough that one changed glyph still shows.
    pub fn comparison_size(width: usize, height: usize) -> (usize, usize) {
        let longest = width.max(height);
        if longest <= Self::LONGEST_SIDE {
            return (width, height);
        }
        ((width * Self::LONGEST_SIDE / longest).max(1), (height * Self::LONGEST_SIDE / longest).max(1))
    }
}
