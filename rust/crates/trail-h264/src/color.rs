//! Pictures as YCbCr 4:2:0, in BT.709 limited range: what every encoder here is told it gets.
//! The weights are 16-bit fixed point; each row of three adds up exactly, so gray stays gray.

const Y_RED: u32 = 11_966;
const Y_GREEN: u32 = 40_254;
const Y_BLUE: u32 = 4_064;
const Y_OFFSET: u32 = (16 << 16) + (1 << 15);

const CB_RED: i32 = -6_596;
const CB_GREEN: i32 = -22_189;
const CB_BLUE: i32 = 28_785;
const CR_RED: i32 = 28_785;
const CR_GREEN: i32 = -26_145;
const CR_BLUE: i32 = -2_640;
/// Chroma weighs the sum of four pixels, so its fixed point has two more bits.
const CHROMA_OFFSET: i32 = (128 << 18) + (1 << 17);

/// Which way a pixel's colors go; its fourth byte is not looked at.
#[derive(Clone, Copy)]
pub(crate) enum Order {
    Bgra,
    Rgba,
}

/// A picture, or a part of one, rows top-down. Only its even part is encoded: 4:2:0 has no odd
/// sizes.
#[derive(Clone, Copy)]
pub(crate) struct Source<'a> {
    pub(crate) bytes: &'a [u8],
    pub(crate) order: Order,
    pub(crate) stride: usize,
    pub(crate) width: usize,
    pub(crate) height: usize,
}

/// Where the chroma goes.
pub(crate) enum Chroma<'a> {
    /// One plane, Cb and Cr interleaved.
    Interleaved { plane: &'a mut [u8], stride: usize },
    /// Two planes with the same stride.
    Planar { cb: &'a mut [u8], cr: &'a mut [u8], stride: usize },
}

/// The planes to fill. `width`×`height` is the coded size: what it has beyond the picture repeats
/// the picture's edge, so the encoder spends nothing on it.
pub(crate) struct Planes<'a> {
    pub(crate) luma: &'a mut [u8],
    pub(crate) luma_stride: usize,
    pub(crate) chroma: Chroma<'a>,
    pub(crate) width: usize,
    pub(crate) height: usize,
}

/// Fills `planes` from `picture`. Both sizes are even and the coded one is not smaller.
pub(crate) fn convert(picture: Source<'_>, planes: &mut Planes<'_>) {
    match picture.order {
        Order::Bgra => convert_ordered::<2, 0>(picture, planes),
        Order::Rgba => convert_ordered::<0, 2>(picture, planes),
    }
}

fn convert_ordered<const RED: usize, const BLUE: usize>(picture: Source<'_>, planes: &mut Planes<'_>) {
    let (width, height) = (picture.width, picture.height);
    debug_assert!(width.is_multiple_of(2) && height.is_multiple_of(2));
    debug_assert!(planes.width >= width && planes.height >= height);
    let row = |y: usize| &picture.bytes[y * picture.stride..][..width * 4];

    for (y, line) in planes.luma.chunks_mut(planes.luma_stride).take(planes.height).enumerate() {
        luma_row::<RED, BLUE>(row(y.min(height - 1)), &mut line[..width]);
        let edge = line[width - 1];
        line[width..planes.width].fill(edge);
    }

    let (columns, coded_columns) = (width / 2, planes.width / 2);
    let pair = |line: usize| {
        let y = line.min(height / 2 - 1) * 2;
        (row(y), row(y + 1))
    };
    match &mut planes.chroma {
        Chroma::Interleaved { plane, stride } => {
            for (line, to) in plane.chunks_mut(*stride).take(planes.height / 2).enumerate() {
                let (top, bottom) = pair(line);
                for (to, (cb, cr)) in to.chunks_exact_mut(2).zip(chroma_row::<RED, BLUE>(top, bottom)) {
                    to.copy_from_slice(&[cb, cr]);
                }
                let edge = [to[columns * 2 - 2], to[columns * 2 - 1]];
                for to in to[columns * 2..coded_columns * 2].chunks_exact_mut(2) {
                    to.copy_from_slice(&edge);
                }
            }
        }
        Chroma::Planar { cb, cr, stride } => {
            let lines = cb.chunks_mut(*stride).zip(cr.chunks_mut(*stride));
            for (line, (to_cb, to_cr)) in lines.take(planes.height / 2).enumerate() {
                let (top, bottom) = pair(line);
                for ((to_cb, to_cr), (cb, cr)) in
                    to_cb.iter_mut().zip(to_cr.iter_mut()).zip(chroma_row::<RED, BLUE>(top, bottom))
                {
                    (*to_cb, *to_cr) = (cb, cr);
                }
                let edge = (to_cb[columns - 1], to_cr[columns - 1]);
                to_cb[columns..coded_columns].fill(edge.0);
                to_cr[columns..coded_columns].fill(edge.1);
            }
        }
    }
}

fn luma_row<const RED: usize, const BLUE: usize>(from: &[u8], to: &mut [u8]) {
    for (to, pixel) in to.iter_mut().zip(from.chunks_exact(4)) {
        let [red, green, blue] = [u32::from(pixel[RED]), u32::from(pixel[1]), u32::from(pixel[BLUE])];
        *to = ((Y_RED * red + Y_GREEN * green + Y_BLUE * blue + Y_OFFSET) >> 16) as u8;
    }
}

/// Cb and Cr of each 2×2 square of the two rows.
fn chroma_row<'a, const RED: usize, const BLUE: usize>(
    top: &'a [u8],
    bottom: &'a [u8],
) -> impl Iterator<Item = (u8, u8)> + 'a {
    top.chunks_exact(8).zip(bottom.chunks_exact(8)).map(|(top, bottom)| {
        let sum = |channel: usize| {
            i32::from(top[channel])
                + i32::from(top[channel + 4])
                + i32::from(bottom[channel])
                + i32::from(bottom[channel + 4])
        };
        let (red, green, blue) = (sum(RED), sum(1), sum(BLUE));
        let cb = (CB_RED * red + CB_GREEN * green + CB_BLUE * blue + CHROMA_OFFSET) >> 18;
        let cr = (CR_RED * red + CR_GREEN * green + CR_BLUE * blue + CHROMA_OFFSET) >> 18;
        (cb as u8, cr as u8)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One color over a 4×2 picture coded as 6×4: its luma, Cb and Cr, everywhere the same.
    fn flat(blue: u8, green: u8, red: u8) -> (u8, u8, u8) {
        let bytes: Vec<u8> = [blue, green, red, 255].repeat(8);
        let picture = Source { bytes: &bytes, order: Order::Bgra, stride: 16, width: 4, height: 2 };
        let (mut luma, mut interleaved) = (vec![0; 8 * 4], vec![0; 8 * 2]);
        let chroma = Chroma::Interleaved { plane: &mut interleaved, stride: 8 };
        convert(picture, &mut Planes { luma: &mut luma, luma_stride: 8, chroma, width: 6, height: 4 });
        let (mut again, mut cb, mut cr) = (vec![0; 6 * 4], vec![0; 3 * 2], vec![0; 3 * 2]);
        let chroma = Chroma::Planar { cb: &mut cb, cr: &mut cr, stride: 3 };
        convert(picture, &mut Planes { luma: &mut again, luma_stride: 6, chroma, width: 6, height: 4 });

        assert!(luma.chunks_exact(8).all(|row| row[..6].iter().all(|value| *value == luma[0]) && row[6..] == [0, 0]));
        assert!(again.iter().all(|value| *value == luma[0]));
        for row in interleaved.chunks_exact(8) {
            assert_eq!(row[..6], [cb[0], cr[0]].repeat(3));
        }
        let bytes: Vec<u8> = [red, green, blue, 255].repeat(8);
        let rgba = Source { bytes: &bytes, order: Order::Rgba, ..picture };
        let (mut same, mut same_cb, mut same_cr) = (vec![0; 4 * 2], vec![0; 2], vec![0; 2]);
        let chroma = Chroma::Planar { cb: &mut same_cb, cr: &mut same_cr, stride: 2 };
        convert(rgba, &mut Planes { luma: &mut same, luma_stride: 4, chroma, width: 4, height: 2 });
        assert_eq!((&same[..], &same_cb[..], &same_cr[..]), (&again[..8], &cb[..2], &cr[..2]));
        assert!(cb.iter().all(|value| *value == cb[0]) && cr.iter().all(|value| *value == cr[0]));
        (luma[0], cb[0], cr[0])
    }

    #[test]
    fn known_colors_land_on_their_bt709_values_edges_included() {
        assert_eq!(flat(0, 0, 0), (16, 128, 128));
        assert_eq!(flat(255, 255, 255), (235, 128, 128));
        assert_eq!(flat(0, 0, 255), (63, 102, 240));
        assert_eq!(flat(0, 255, 0), (173, 42, 26));
        assert_eq!(flat(255, 0, 0), (32, 240, 118));
    }
}
