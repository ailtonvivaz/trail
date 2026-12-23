//! A single-display video's pictures as one movie: its segments one after the other, each picture
//! on screen until the next. A stretch nobody recorded holds the last picture before it.

use std::path::PathBuf;

use trail_base::TrailError;
use trail_h264::H264FileDecoder;
use trail_media_drawing::{CGPoint, CGRect, CGSize, Picture};
use trail_screen_recording::{RecordedPicture, RecordedVideoFile};

use super::explained;
use super::movie::NO_MEDIA;

/// The Mac's writer rounds a picture's time to 1/600 s: one this close before its segment's start
/// is the segment's first. Those before it are a black placeholder.
const ROUNDING: u64 = 1_666_667;

pub(crate) struct Segment {
    pub file: PathBuf,
    pub start_nanoseconds: u64,
    /// The part of the coded picture that shows, from its top left.
    pub visible: (usize, usize),
}

/// One picture of the movie.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Shown {
    segment: usize,
    /// Its place among the segment's pictures.
    index: usize,
    /// When it comes on screen, on the recording's clock.
    pub at: u64,
}

struct Open {
    segment: usize,
    file: RecordedVideoFile,
    pictures: Vec<RecordedPicture>,
    decoder: H264FileDecoder,
    /// The next access unit to decode.
    next: usize,
}

pub(crate) struct Pictures {
    segments: Vec<Segment>,
    shown: Vec<Shown>,
    open: Option<Open>,
    current: Option<(usize, Picture)>,
}

fn unreadable(error: impl std::fmt::Display) -> String {
    format!("A video segment cannot be read: {error}")
}

fn undecoded(error: TrailError) -> String {
    unreadable(explained(&error))
}

impl Pictures {
    pub(crate) fn of(mut segments: Vec<Segment>) -> Result<Self, String> {
        segments.sort_by_key(|segment| segment.start_nanoseconds);
        let mut shown: Vec<Shown> = Vec::new();
        for (segment, place) in segments.iter().enumerate() {
            let file = RecordedVideoFile::open(&place.file).map_err(unreadable)?;
            let mut own = file
                .pictures
                .iter()
                .enumerate()
                .filter(|(_, picture)| picture.at_nanoseconds.saturating_add(ROUNDING) >= place.start_nanoseconds)
                .map(|(index, picture)| Shown {
                    segment,
                    index,
                    at: picture.at_nanoseconds.max(place.start_nanoseconds),
                })
                .peekable();
            // A segment takes over from the one before it with its first picture.
            if let Some(first) = own.peek() {
                let first = first.at;
                shown.retain(|picture| picture.at < first);
            }
            shown.extend(own);
        }
        // The movie never opens black: the first picture is there from the start.
        shown.first_mut().ok_or(NO_MEDIA)?.at = 0;
        Ok(Self { segments, shown, open: None, current: None })
    }

    pub(crate) fn shown(&self) -> &[Shown] {
        &self.shown
    }

    /// Which picture is on screen at `t`.
    pub(crate) fn index_at(&self, t: u64) -> usize {
        self.shown.partition_point(|picture| picture.at <= t).saturating_sub(1)
    }

    /// Decodes the picture at `index`. Ask for them in order: going back starts its segment again.
    pub(crate) fn picture(&mut self, index: usize) -> Result<Picture, String> {
        if let Some((_, picture)) = self.current.as_ref().filter(|(current, _)| *current == index) {
            return Ok(picture.clone());
        }
        let shown = *self.shown.get(index).ok_or(NO_MEDIA)?;
        let visible = self.segments[shown.segment].visible;
        let mut open = match self.open.take() {
            Some(open) if open.segment == shown.segment && open.decoder.pictures() <= shown.index as u64 => open,
            _ => {
                let mut file = RecordedVideoFile::open(&self.segments[shown.segment].file).map_err(unreadable)?;
                let decoder = H264FileDecoder::open(&file.configuration).map_err(undecoded)?;
                let pictures = std::mem::take(&mut file.pictures);
                Open { segment: shown.segment, file, pictures, decoder, next: 0 }
            }
        };
        let wanted = shown.index as u64;
        let mut decoded = None;
        while open.decoder.pictures() <= wanted {
            let Some(unit) = open.pictures.get(open.next) else {
                decoded = open.decoder.finish(wanted).map_err(undecoded)?;
                break;
            };
            let payload = open.file.payload(unit).map_err(unreadable)?;
            decoded = open.decoder.decode(&payload, wanted).map_err(undecoded)?;
            open.next += 1;
        }
        self.open = Some(open);
        let picture = decoded.and_then(|picture| Picture::from_opaque(picture.width, picture.height, picture.rgba));
        let picture = match (picture, &self.current) {
            (Some(picture), _) => without_padding(picture, visible),
            // The decoder kept the screen as it was.
            (None, Some((_, last))) => last.clone(),
            (None, None) => return Err(unreadable("its first picture does not decode")),
        };
        self.current = Some((index, picture.clone()));
        Ok(picture)
    }
}

fn without_padding(picture: Picture, (width, height): (usize, usize)) -> Picture {
    let fits = width > 0 && height > 0 && width <= picture.width() && height <= picture.height();
    if !fits || (width, height) == (picture.width(), picture.height()) {
        return picture;
    }
    let size = CGSize { width: width as f64, height: height as f64 };
    picture.cropped(CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size }).unwrap_or(picture)
}

#[cfg(test)]
mod tests {
    use super::super::test_support::write_movie;
    use super::*;

    const SECOND: u64 = 1_000_000_000;

    #[test]
    fn segments_play_one_after_the_other_and_a_gap_holds_the_last_picture() {
        let folder = tempfile::tempdir().unwrap();
        let (dark, light) = ([40, 40, 40, 255], [220, 220, 220, 255]);
        // Each segment runs on the video's clock and opens on a picture before its first real one.
        write_movie(&folder.path().join("0001.mp4"), (160, 96), dark, &[0.0, 0.002, 0.5, 1.0], None);
        write_movie(&folder.path().join("0002.mp4"), (160, 96), light, &[0.0, 4.002, 4.5], Some(5.0));
        let segment = |file: &str, start_nanoseconds| Segment {
            file: folder.path().join(file),
            start_nanoseconds,
            visible: (160, 96),
        };
        let mut pictures = Pictures::of(vec![segment("0002.mp4", 4 * SECOND), segment("0001.mp4", 0)]).unwrap();

        assert_eq!(pictures.shown().len(), 6);
        assert_eq!(pictures.index_at(3 * SECOND), 3);
        let mut gray = |t: u64| pictures.picture(pictures.index_at(t)).unwrap().pixels()[0];
        assert!(gray(0) < 60 && gray(3 * SECOND) < 60 && gray(5 * SECOND) > 200);
        // Going back reads the segment again.
        assert!(gray(SECOND) < 60);
    }
}
