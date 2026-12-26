//! An Android Camera video on the processor: the fitted copy and its first picture.

use std::path::Path;

use trail_android_tools::{
    ANDROID_CAMERA_VIDEO_IS_HEVC, AndroidCameraAffine, AndroidCameraCanvas, AndroidCameraRect,
    AndroidCameraVideoPlacement,
};
use trail_base::TrailError;
use trail_h264::{DecodedPicture, H264FileDecoder};
use trail_logging::LogValue;
use trail_media_drawing::{Bitmap, CGPoint, CGRect, CGSize, Picture};
use trail_screen_recording::RecordedVideoFile;
use trail_stream::ScreenStreamCodec;
use trail_tools::CameraSourceFit;

use super::explained;
use super::output::Output;
use crate::LOG;
use crate::export_queue::Cancellation;

/// The camera shows a picture at least this often, and at most 60 times a second.
const LONGEST_FRAME: u64 = 1_000_000_000 / 15;
const SHORTEST_FRAME: u64 = 1_000_000_000 / 60;

pub(crate) enum CameraVideoFailure {
    InvalidSource(&'static str),
    Export(String),
}

fn export(reason: impl Into<String>) -> CameraVideoFailure {
    CameraVideoFailure::Export(reason.into())
}

fn not_video(error: impl std::fmt::Display) -> CameraVideoFailure {
    LOG.debug("Android Camera video source unreadable", &[("error", LogValue::private(error))]);
    CameraVideoFailure::InvalidSource("source_is_not_video")
}

fn undecoded(error: TrailError) -> CameraVideoFailure {
    not_video(explained(&error))
}

/// A video anyone recorded, its pictures asked for in the order they show.
struct Source {
    file: RecordedVideoFile,
    decoder: H264FileDecoder,
    /// The next access unit to decode.
    next: usize,
    /// When each picture comes on screen, in order.
    times: Vec<u64>,
    /// What the decoder held at the end of the file, and the place of the first of them.
    held: Option<(usize, Vec<DecodedPicture>)>,
}

impl Source {
    fn open(path: &Path) -> Result<Self, CameraVideoFailure> {
        let file = RecordedVideoFile::open(path).map_err(not_video)?;
        if file.codec != ScreenStreamCodec::H264 {
            return Err(CameraVideoFailure::InvalidSource(ANDROID_CAMERA_VIDEO_IS_HEVC));
        }
        let mut times: Vec<u64> = file.pictures.iter().map(|picture| picture.at_nanoseconds).collect();
        times.sort_unstable();
        if times.is_empty() || file.size.0 == 0 || file.size.1 == 0 || file.end_nanoseconds == 0 {
            return Err(CameraVideoFailure::InvalidSource("source_has_no_video"));
        }
        let decoder = H264FileDecoder::open(&file.configuration).map_err(undecoded)?;
        Ok(Self { file, decoder, next: 0, times, held: None })
    }

    /// Which picture is on screen at `t`.
    fn index_at(&self, t: u64) -> usize {
        self.times.partition_point(|time| *time <= t).saturating_sub(1)
    }

    /// The picture at `index`, past every one already asked for. `None` when the file's stream ends
    /// before it: the last one stays on screen.
    fn picture(&mut self, index: usize) -> Result<Option<DecodedPicture>, CameraVideoFailure> {
        while self.held.is_none() && self.decoder.pictures() <= index as u64 {
            let Some(unit) = self.file.pictures.get(self.next).copied() else {
                let first = self.decoder.pictures() as usize;
                self.held = Some((first, self.decoder.remaining().map_err(undecoded)?));
                break;
            };
            let payload = self.file.payload(&unit).map_err(not_video)?;
            self.next += 1;
            if let Some(picture) = self.decoder.decode(&payload, index as u64).map_err(undecoded)? {
                return Ok(Some(picture));
            }
        }
        let Some((first, held)) = &mut self.held else { return Ok(None) };
        let Some(place) = index.checked_sub(*first).filter(|place| *place < held.len()) else { return Ok(None) };
        *first = index + 1;
        Ok(held.drain(..=place).next_back())
    }

    fn affine(&self) -> AndroidCameraAffine {
        let [a, b, c, d] = self.file.orientation;
        AndroidCameraAffine { a, b, c, d, ..AndroidCameraAffine::IDENTITY }
    }

    /// How long each picture of the copy stays: the closest two of the source are.
    fn frame(&self) -> u64 {
        let gaps = self.times.windows(2).map(|pair| pair[1] - pair[0]).filter(|gap| *gap > 0);
        gaps.min().unwrap_or(LONGEST_FRAME).clamp(SHORTEST_FRAME, LONGEST_FRAME)
    }
}

/// How a file's pictures are turned upright: quarter turns and flips.
#[derive(Clone, Copy)]
struct Turn {
    sideways: bool,
    /// Whether a step right, and a step down, in the upright picture goes back in the stored one.
    right: bool,
    down: bool,
}

impl Turn {
    fn new([a, b, c, d]: [f64; 4]) -> Self {
        let sideways = b.abs() > a.abs();
        let (right, down) = if sideways { (c < 0.0, b < 0.0) } else { (a < 0.0, d < 0.0) };
        Self { sideways, right, down }
    }

    /// The size, upright or stored, of a picture whose other size is this one.
    fn size(self, (width, height): (usize, usize)) -> (usize, usize) {
        if self.sideways { (height, width) } else { (width, height) }
    }

    /// Where `area` of an upright picture of `size` lies in the stored one, rows from the top.
    fn stored(self, area: AndroidCameraRect, size: (usize, usize)) -> AndroidCameraRect {
        let AndroidCameraRect { x, y, width, height } = area;
        let across = if self.right { size.0 as f64 - x - width } else { x };
        let along = if self.down { size.1 as f64 - y - height } else { y };
        if self.sideways {
            AndroidCameraRect { x: along, y: across, width: height, height: width }
        } else {
            AndroidCameraRect { x: across, y: along, width, height }
        }
    }

    /// Turns stored RGBA rows upright, to `size`.
    fn upright(self, stored: &[u8], size: (usize, usize)) -> Vec<u8> {
        let stride = self.size(size).0;
        let mut turned = Vec::with_capacity(stored.len());
        for y in 0..size.1 {
            let y = if self.down { size.1 - 1 - y } else { y };
            for x in 0..size.0 {
                let x = if self.right { size.0 - 1 - x } else { x };
                let (column, row) = if self.sideways { (y, x) } else { (x, y) };
                turned.extend_from_slice(&stored[(row * stride + column) * 4..][..4]);
            }
        }
        turned
    }
}

/// A picture of `size` with the decoded one upright in `area` (rows from the top), clear around it:
/// premultiplied RGBA. It is turned once it has its final size, which is far fewer pixels.
fn drawn(picture: DecodedPicture, turn: Turn, area: AndroidCameraRect, size: (usize, usize)) -> Option<Vec<u8>> {
    let picture = Picture::from_opaque(picture.width, picture.height, picture.rgba)?;
    let (width, height) = turn.size(size);
    let area = turn.stored(area, size);
    let bitmap = Bitmap::rgba(width, height)?;
    // Bitmaps are y up.
    let origin = CGPoint { x: area.x, y: height as f64 - area.y - area.height };
    bitmap.draw(&picture, CGRect { origin, size: CGSize { width: area.width, height: area.height } });
    let stored = bitmap.picture()?;
    Some(turn.upright(stored.pixels(), size))
}

/// The decoded picture in its place in the safe area, over the canvas background.
fn placed(
    picture: DecodedPicture,
    turn: Turn,
    placement: &AndroidCameraVideoPlacement,
    canvas: AndroidCameraCanvas,
) -> Option<Picture> {
    let side = |side: i64| usize::try_from(side).ok();
    let safe = canvas.safe_area();
    let (width, height) = (side(canvas.width)?, side(canvas.height)?);
    let (left, top) = (side(safe.x)?, side(safe.y)?);
    let size = (side(safe.width)?, side(safe.height)?);
    let mut area = placement.drawn_rect;
    area.x -= safe.x as f64;
    area.y -= safe.y as f64;
    let over = drawn(picture, turn, area, size)?;

    let level = canvas.background.component();
    let mut pixels = [level, level, level, u8::MAX].repeat(width * height);
    for (row, over) in pixels.chunks_exact_mut(width * 4).skip(top).zip(over.chunks_exact(size.0 * 4)) {
        for (below, over) in row[left * 4..].chunks_exact_mut(4).zip(over.chunks_exact(4)) {
            let rest = u32::from(u8::MAX - over[3]);
            for (below, over) in below[..3].iter_mut().zip(over) {
                *below = (u32::from(*over) + (u32::from(*below) * rest + 127) / 255).min(255) as u8;
            }
        }
    }
    Picture::from_opaque(width, height, pixels)
}

pub(crate) fn compose(
    source: &Path,
    destination: &Path,
    canvas: AndroidCameraCanvas,
    fit: CameraSourceFit,
    cancellation: &Cancellation,
) -> Result<(), CameraVideoFailure> {
    let failed = |error: TrailError| export(explained(&error));
    let mut source = Source::open(source)?;
    let (width, height) = source.file.size;
    let placement = AndroidCameraVideoPlacement::new(f64::from(width), f64::from(height), source.affine(), canvas, fit);
    let size = (usize::try_from(canvas.width).unwrap_or(0), usize::try_from(canvas.height).unwrap_or(0));
    let mut output = Output::create(destination, size, (size.0 * size.1 * 12).max(2_000_000)).map_err(failed)?;

    let turn = Turn::new(source.file.orientation);
    let upright = turn.size((width as usize, height as usize));
    source.decoder = source.decoder.halved(placement.drawn_rect.width * 2.0 <= upright.0 as f64);
    let (frame, end) = (source.frame(), source.file.end_nanoseconds);
    let mut current: Option<(usize, Picture)> = None;
    // The Emulator plays the copy at a steady rate, so a picture that stays is written again.
    // Times are rounded down, each on its own: what is due this close to a frame is due with it.
    let rounding = frame / 4;
    let mut at = 0;
    while at == 0 || at + rounding < end {
        if cancellation.is_cancelled() {
            return Err(export("cancelled"));
        }
        let index = source.index_at(at + rounding);
        if current.as_ref().is_none_or(|(shown, _)| *shown != index)
            && let Some(decoded) = source.picture(index)?
        {
            let picture = placed(decoded, turn, &placement, canvas).ok_or_else(|| export("frame_drawing"))?;
            current = Some((index, picture));
        }
        let (_, picture) = current.as_ref().ok_or(CameraVideoFailure::InvalidSource("source_has_no_video"))?;
        output.write_whole(picture, at).map_err(failed)?;
        at += frame;
    }
    output.finish(end, None, None, &[]).map_err(failed)
}

/// The video's first picture filling a `canvas`-sized frame, center-cropped: RGB rows.
pub(crate) fn poster(video: &Path, canvas: AndroidCameraCanvas) -> Result<Vec<u8>, CameraVideoFailure> {
    let mut source = Source::open(video)?;
    let first = source.index_at(0);
    let decoded = source.picture(first)?.ok_or(CameraVideoFailure::InvalidSource("source_has_no_video"))?;
    let turn = Turn::new(source.file.orientation);
    let (width, height) = (canvas.width.max(1) as usize, canvas.height.max(1) as usize);
    // The Emulator's frame: the picture scaled to fill it, centered, the excess cropped.
    let own = turn.size((decoded.width, decoded.height));
    let scale = (width as f64 / own.0 as f64).max(height as f64 / own.1 as f64);
    let (drawn_width, drawn_height) = (own.0 as f64 * scale, own.1 as f64 * scale);
    let area = AndroidCameraRect {
        x: (width as f64 - drawn_width) / 2.0,
        y: (height as f64 - drawn_height) / 2.0,
        width: drawn_width,
        height: drawn_height,
    };
    let pixels = drawn(decoded, turn, area, (width, height)).ok_or_else(|| export("poster_image"))?;
    Ok(pixels.chunks_exact(4).flat_map(|pixel| [pixel[0], pixel[1], pixel[2]]).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Another program's file, lying on its side: 24 pictures whose left half brightens from one to
    /// the next, stored in the order they are decoded, which is not the one they show in.
    #[test]
    fn a_turned_video_whose_pictures_are_stored_out_of_order_plays_upright_and_in_order() {
        let folder = tempfile::tempdir().unwrap();
        let (source, copy) = (folder.path().join("source.mp4"), folder.path().join("copy.mp4"));
        std::fs::write(&source, include_bytes!("../tests/fixtures/turned_with_b_pictures.mp4")).unwrap();
        let background = trail_android_tools::AndroidCameraBackground::Black;
        let canvas = AndroidCameraCanvas { width: 640, height: 480, background };

        assert!(compose(&source, &copy, canvas, CameraSourceFit::Contain, &Cancellation::default()).is_ok());

        // Upright it is 96 x 160: 288 x 480 in the middle of the safe area, the left half on top.
        let top = super::super::test_support::greens(&copy, 180, 120);
        assert_eq!(top.len(), 24);
        assert!(top.windows(2).all(|pair| pair[0].1 < pair[1].1), "{top:?}");
        assert!(super::super::test_support::greens(&copy, 180, 400).iter().all(|(_, green)| *green < 30));
        assert!(super::super::test_support::greens(&copy, 10, 120).iter().all(|(_, green)| *green < 30));
        let end = RecordedVideoFile::open(&copy).unwrap().end_nanoseconds;
        assert!(end.abs_diff(800_000_000) < 2_000_000, "{end}");
    }

    #[test]
    fn a_picture_is_turned_as_its_file_says() {
        // Two pixels across and one down: 1 then 2.
        let seen = |orientation: [f64; 4]| {
            let picture = DecodedPicture { width: 2, height: 1, rgba: vec![1, 1, 1, 255, 2, 2, 2, 255] };
            let turn = Turn::new(orientation);
            let size = turn.size((2, 1));
            let area = AndroidCameraRect { x: 0.0, y: 0.0, width: size.0 as f64, height: size.1 as f64 };
            let pixels = drawn(picture, turn, area, size).unwrap();
            (size, pixels.into_iter().step_by(4).collect::<Vec<u8>>())
        };
        assert_eq!(seen([1.0, 0.0, 0.0, 1.0]), ((2, 1), vec![1, 2]));
        assert_eq!(seen([-1.0, 0.0, 0.0, -1.0]), ((2, 1), vec![2, 1]));
        // A quarter turn clockwise puts the left end on top; the other way, at the bottom.
        assert_eq!(seen([0.0, 1.0, -1.0, 0.0]), ((1, 2), vec![1, 2]));
        assert_eq!(seen([0.0, -1.0, 1.0, 0.0]), ((1, 2), vec![2, 1]));
        // Mirrored.
        assert_eq!(seen([-1.0, 0.0, 0.0, 1.0]), ((2, 1), vec![2, 1]));
    }

    #[test]
    fn an_area_of_the_upright_picture_is_found_in_the_stored_one() {
        let area = AndroidCameraRect { x: 1.0, y: 2.0, width: 3.0, height: 5.0 };
        let clockwise = Turn::new([0.0, 1.0, -1.0, 0.0]).stored(area, (10, 20));
        assert_eq!(clockwise, AndroidCameraRect { x: 2.0, y: 6.0, width: 5.0, height: 3.0 });
        let around = Turn::new([-1.0, 0.0, 0.0, -1.0]).stored(area, (10, 20));
        assert_eq!(around, AndroidCameraRect { x: 6.0, y: 13.0, width: 3.0, height: 5.0 });
    }
}
