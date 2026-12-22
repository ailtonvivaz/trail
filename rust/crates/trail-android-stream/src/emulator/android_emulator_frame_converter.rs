//! Turns an Emulator host frame (RGB888 or RGBA8888, rows top-down) into an upright BGRA picture the
//! encoder takes, and samples the visual-observation luma from it.

use trail_android_control::AndroidEmulatorScreenPixelFormat;
use trail_base::TrailResult;
use trail_runtime::visual_observation_limits;

use super::h264_encoder::{H264Picture, h264_picture_failure};

/// Quarter turns move square blocks of this side, which the compiler turns into vector code.
const BLOCK: usize = 8;
/// Blocks are visited in squares of this many pixels, small enough to stay in the cache.
const TILE: usize = 64;

/// Writes straight into the encoder's picture: no allocation and no second copy per frame.
#[derive(Debug, Clone, Copy)]
pub struct AndroidEmulatorFrameConverter;

impl AndroidEmulatorFrameConverter {
    /// The upright size of a `width`×`height` frame after `clockwise_turns`.
    pub fn upright_size(width: i64, height: i64, clockwise_turns: i64) -> (i64, i64) {
        if clockwise_turns % 2 == 0 { (width, height) } else { (height, width) }
    }

    /// Fills `picture`, which has the upright size, with the frame turned `clockwise_turns`.
    pub fn upright(
        picture: &mut dyn H264Picture,
        pixels: &[u8],
        format: AndroidEmulatorScreenPixelFormat,
        width: i64,
        height: i64,
        clockwise_turns: i64,
    ) -> TrailResult<()> {
        let Some(bytes_per_pixel) = format.bytes_per_pixel().filter(|_| width > 0 && height > 0) else {
            return Err(failure("frame_format_unsupported"));
        };
        let (width, height) = (width as usize, height as usize);
        if pixels.len() < width * height * bytes_per_pixel {
            return Err(failure("frame_truncated"));
        }
        let turns = clockwise_turns.rem_euclid(4);
        let output = if turns % 2 == 0 { (width, height) } else { (height, width) };
        if (picture.width(), picture.height()) != output {
            return Err(failure("pixel_buffer_size_mismatch"));
        }
        let source = &pixels[..width * height * bytes_per_pixel];
        let mut written = false;
        picture.write(&mut |target, stride| {
            if stride < output.0 * 4 || target.len() < stride * output.1 {
                return;
            }
            written = true;
            match bytes_per_pixel {
                4 => write_bgra::<4>(target, stride, source, width, height, turns),
                _ => write_bgra::<3>(target, stride, source, width, height, turns),
            }
        })?;
        if written { Ok(()) } else { Err(failure("pixel_buffer_base_unavailable")) }
    }

    /// The bounded luma sample of an upright picture, with the same sampling and weights as the
    /// screenshot sampler so thresholds mean the same.
    pub fn luma(picture: &dyn H264Picture) -> TrailResult<Vec<u8>> {
        let (width, height) = (picture.width(), picture.height());
        if width == 0 || height == 0 {
            return Err(failure("pixel_buffer_base_unavailable"));
        }
        let sample_width = visual_observation_limits::SAMPLE_WIDTH;
        let sample_height = visual_observation_limits::SAMPLE_HEIGHT;
        let mut output = vec![0; visual_observation_limits::SAMPLE_BYTE_COUNT];
        let mut sampled = false;
        picture.read(&mut |bgra, stride| {
            if stride < width * 4 || bgra.len() < stride * height {
                return;
            }
            sampled = true;
            for sample_y in 0..sample_height {
                let source_y = (height - 1).min(((sample_y * 2 + 1) * height) / (sample_height * 2));
                for sample_x in 0..sample_width {
                    let source_x = (width - 1).min(((sample_x * 2 + 1) * width) / (sample_width * 2));
                    let at = source_y * stride + source_x * 4;
                    let [blue, green, red] = [u16::from(bgra[at]), u16::from(bgra[at + 1]), u16::from(bgra[at + 2])];
                    output[sample_y * sample_width + sample_x] = ((54 * red + 183 * green + 19 * blue) >> 8) as u8;
                }
            }
        })?;
        if sampled { Ok(output) } else { Err(failure("pixel_buffer_base_unavailable")) }
    }
}

/// One source pixel (RGB or RGBA) as BGRA. A turned alpha is the source's; RGB has none and becomes
/// opaque.
#[inline(always)]
fn bgra<const BYTES: usize>(pixel: &[u8]) -> [u8; 4] {
    let alpha = if BYTES == 4 { pixel[3] } else { 255 };
    [pixel[2], pixel[1], pixel[0], alpha]
}

/// Writes the `width`×`height` `source` into `target` as BGRA turned `turns` clockwise quarter
/// turns. `target` rows are `stride` bytes apart; what lies beyond a row's pixels is left alone.
fn write_bgra<const BYTES: usize>(
    target: &mut [u8],
    stride: usize,
    source: &[u8],
    width: usize,
    height: usize,
    turns: i64,
) {
    let source_stride = width * BYTES;
    match turns {
        0 => {
            for (to, from) in target.chunks_exact_mut(stride).zip(source.chunks_exact(source_stride)) {
                for (to, from) in to[..width * 4].chunks_exact_mut(4).zip(from.chunks_exact(BYTES)) {
                    to.copy_from_slice(&bgra::<BYTES>(from));
                }
            }
        }
        2 => {
            for (to, from) in target.chunks_exact_mut(stride).take(height).zip(source.chunks_exact(source_stride).rev())
            {
                for (to, from) in to[..width * 4].chunks_exact_mut(4).zip(from.chunks_exact(BYTES).rev()) {
                    to.copy_from_slice(&bgra::<BYTES>(from));
                }
            }
        }
        _ => turn_quarter::<BYTES>(target, stride, source, width, height, turns == 1),
    }
}

/// A quarter turn: output row `y` is a source column, read upwards when turning clockwise and
/// downwards otherwise. The output is `height` wide and `width` tall.
fn turn_quarter<const BYTES: usize>(
    target: &mut [u8],
    stride: usize,
    source: &[u8],
    width: usize,
    height: usize,
    clockwise: bool,
) {
    let source_stride = width * BYTES;
    // Where the output pixel (x, y) comes from.
    let from = |x: usize, y: usize| if clockwise { (y, height - 1 - x) } else { (width - 1 - y, x) };
    let (blocked_width, blocked_height) = (height - height % BLOCK, width - width % BLOCK);

    // Both turns walk the source rows left to right, which memory is read ahead for.
    let line_of = |block: usize| if clockwise { block } else { blocked_height / BLOCK - 1 - block };
    for tile_y in (0..blocked_height / BLOCK).step_by(TILE / BLOCK) {
        for tile_x in (0..blocked_width).step_by(TILE) {
            for block in tile_y..(blocked_height / BLOCK).min(tile_y + TILE / BLOCK) {
                let y = line_of(block) * BLOCK;
                for x in (tile_x..blocked_width.min(tile_x + TILE)).step_by(BLOCK) {
                    // The block's source rows, one per output column, converted as they are read.
                    let first_column = if clockwise { y } else { width - BLOCK - y };
                    let mut columns = [[0u32; BLOCK]; BLOCK];
                    for (offset, pixels) in columns.iter_mut().enumerate() {
                        let row = if clockwise { height - 1 - (x + offset) } else { x + offset };
                        let at = row * source_stride + first_column * BYTES;
                        let run = &source[at..at + BLOCK * BYTES];
                        for (to, pixel) in pixels.iter_mut().zip(run.chunks_exact(BYTES)) {
                            *to = u32::from_le_bytes(bgra::<BYTES>(pixel));
                        }
                    }
                    for line in 0..BLOCK {
                        let column = if clockwise { line } else { BLOCK - 1 - line };
                        let at = (y + line) * stride + x * 4;
                        let row = &mut target[at..at + BLOCK * 4];
                        for (to, pixels) in row.chunks_exact_mut(4).zip(&columns) {
                            to.copy_from_slice(&pixels[column].to_le_bytes());
                        }
                    }
                }
            }
        }
    }

    // What the blocks do not cover: the right and bottom edges.
    for y in 0..width {
        let start = if y < blocked_height { blocked_width } else { 0 };
        for x in start..height {
            let (from_x, from_y) = from(x, y);
            let at = from_y * source_stride + from_x * BYTES;
            target[y * stride + x * 4..][..4].copy_from_slice(&bgra::<BYTES>(&source[at..at + BYTES]));
        }
    }
}

fn failure(reason: &str) -> trail_base::TrailError {
    h264_picture_failure(reason, 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::emulator::test_picture::TestPicture;

    /// 3×2, each pixel numbered in its red channel.
    fn numbered(bytes_per_pixel: usize) -> Vec<u8> {
        (0..6u8).flat_map(|pixel| [pixel, 100, 200, 7].into_iter().take(bytes_per_pixel)).collect()
    }

    fn reds(picture: &TestPicture) -> Vec<Vec<u8>> {
        picture.rows().map(|row| row.chunks_exact(4).map(|pixel| pixel[2]).collect()).collect()
    }

    fn converted(format: AndroidEmulatorScreenPixelFormat, turns: i64) -> TestPicture {
        let (width, height) = AndroidEmulatorFrameConverter::upright_size(3, 2, turns);
        let mut picture = TestPicture::new(width as usize, height as usize);
        let pixels = numbered(format.bytes_per_pixel().unwrap());
        AndroidEmulatorFrameConverter::upright(&mut picture, &pixels, format, 3, 2, turns).unwrap();
        picture
    }

    #[test]
    fn turns_pixels_clockwise_into_the_pictures_rows() {
        for format in [AndroidEmulatorScreenPixelFormat::Rgb888, AndroidEmulatorScreenPixelFormat::Rgba8888] {
            assert_eq!(reds(&converted(format, 0)), [vec![0, 1, 2], vec![3, 4, 5]]);
            assert_eq!(reds(&converted(format, 1)), [vec![3, 0], vec![4, 1], vec![5, 2]]);
            assert_eq!(reds(&converted(format, 2)), [vec![5, 4, 3], vec![2, 1, 0]]);
            assert_eq!(reds(&converted(format, 3)), [vec![2, 5], vec![1, 4], vec![0, 3]]);
            assert_eq!(reds(&converted(format, -1)), reds(&converted(format, 3)));
        }
    }

    #[test]
    fn writes_bgra_keeps_the_alpha_and_leaves_the_row_padding() {
        let opaque = converted(AndroidEmulatorScreenPixelFormat::Rgb888, 0);
        let kept = converted(AndroidEmulatorScreenPixelFormat::Rgba8888, 1);

        assert_eq!(opaque.rows().next().unwrap()[..4], [200, 100, 0, 255]);
        assert_eq!(kept.rows().next().unwrap()[..4], [200, 100, 3, 7]);
        assert!(opaque.padding_untouched() && kept.padding_untouched());
    }

    #[test]
    fn turns_a_frame_larger_than_one_tile() {
        let (width, height) = (TILE * 2 + 3, TILE + BLOCK + 5);
        let pixels: Vec<u8> = (0..width * height).flat_map(|at| [(at % width) as u8, (at / width) as u8, 0]).collect();
        for turns in [1, 3] {
            let mut picture = TestPicture::new(height, width);
            AndroidEmulatorFrameConverter::upright(
                &mut picture,
                &pixels,
                AndroidEmulatorScreenPixelFormat::Rgb888,
                width as i64,
                height as i64,
                turns,
            )
            .unwrap();
            for (y, row) in picture.rows().enumerate() {
                for (x, pixel) in row.chunks_exact(4).enumerate() {
                    let from = if turns == 1 { (y, height - 1 - x) } else { (width - 1 - y, x) };
                    assert_eq!((usize::from(pixel[2]), usize::from(pixel[1])), from, "turns {turns} at {x},{y}");
                }
            }
        }
    }

    #[test]
    fn refuses_a_truncated_frame_and_a_picture_of_another_size() {
        let format = AndroidEmulatorScreenPixelFormat::Rgb888;
        let mut picture = TestPicture::new(3, 2);
        let reason = |result: TrailResult<()>| result.unwrap_err().detail_value("reason").map(str::to_owned);

        let truncated = AndroidEmulatorFrameConverter::upright(&mut picture, &[0; 17], format, 3, 2, 0);
        let turned = AndroidEmulatorFrameConverter::upright(&mut picture, &numbered(3), format, 3, 2, 1);

        assert_eq!(reason(truncated).as_deref(), Some("frame_truncated"));
        assert_eq!(reason(turned).as_deref(), Some("pixel_buffer_size_mismatch"));
    }

    #[test]
    fn samples_luma_across_the_row_padding() {
        let mut picture = TestPicture::new(3, 2);
        AndroidEmulatorFrameConverter::upright(
            &mut picture,
            &[255; 18],
            AndroidEmulatorScreenPixelFormat::Rgb888,
            3,
            2,
            0,
        )
        .unwrap();

        let luma = AndroidEmulatorFrameConverter::luma(&picture).unwrap();

        assert_eq!(luma, vec![255; visual_observation_limits::SAMPLE_BYTE_COUNT]);
    }
}
