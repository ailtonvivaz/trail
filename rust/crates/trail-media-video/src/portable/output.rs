//! An exported MP4 being written: H.264 pictures that stay until the next one, the recording's
//! sound and the captions as subtitles.

use std::io;
use std::path::{Path, PathBuf};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_h264::{FilePicture, H264FileEncoder};
use trail_logging::LogValue;
use trail_media_drawing::{Picture, PixelArea, VideoCaption};
use trail_media_sound::write_edited_sound;
use trail_runtime::VideoTimeMap;
use trail_screen_recording::{Companion, TimedText, join_tracks, write_texts};

use super::encoding::Encoding;
use crate::LOG;
use crate::caption_timeline::timeline;

/// The recording's sound file and where its first sample plays.
pub(crate) struct Sound {
    pub file: PathBuf,
    pub start_nanoseconds: u64,
}

/// The files a movie is put together from, gone with it.
struct Parts(PathBuf);

impl Parts {
    fn pictures(&self) -> PathBuf {
        self.0.join("pictures.mp4")
    }
}

impl Parts {
    /// Beside `file`, the movie they become.
    fn of(file: &Path) -> io::Result<Self> {
        let name = file.file_name().unwrap_or_default().to_string_lossy();
        let folder = file.with_file_name(format!(".{name}.parts"));
        std::fs::create_dir_all(&folder)?;
        Ok(Self(folder))
    }

    fn captions(&self) -> PathBuf {
        self.0.join("captions.mp4")
    }
}

impl Drop for Parts {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0) {
            LOG.debug("Export parts not removed", &[("error", LogValue::error(&error))]);
        }
    }
}

pub(crate) struct Output {
    file: PathBuf,
    size: (usize, usize),
    /// The last picture written.
    picture: FilePicture,
    /// Closes its file before `parts` removes the folder it is in.
    encoding: Encoding,
    parts: Parts,
}

pub(super) fn failed(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The export file could not be written.")
        .detail("cause", cause.to_string())
}

/// OpenH264 accepts up to 3840 by 2160 in either orientation. Scale before drawing so
/// the picture, captions and encoded track all use the same even dimensions.
pub(super) fn video_size((width, height): (usize, usize)) -> (usize, usize) {
    let scale = (3840.0 / width.max(height) as f64).min(2160.0 / width.min(height) as f64);
    if scale >= 1.0 {
        return (width, height);
    }
    let side = |pixels: usize| ((pixels as f64 * scale / 2.0).round() as usize).max(1) * 2;
    (side(width), side(height))
}

impl Output {
    /// `size` has even sides.
    pub(crate) fn create(file: &Path, size: (usize, usize), bit_rate: usize) -> TrailResult<Self> {
        let encoder = H264FileEncoder::open(size, bit_rate)?;
        let parts = Parts::of(file).map_err(failed)?;
        let encoding = Encoding::start(encoder, parts.pictures())?;
        Ok(Self { file: file.to_path_buf(), size, picture: FilePicture::new(size.0, size.1), encoding, parts })
    }

    /// The picture at `at` nanoseconds: the last one, with the pixels of `rgba` in the `changed`
    /// areas. `rgba` is a whole picture of the output's size, its rows top-down and back to back.
    pub(crate) fn write(&mut self, rgba: &[u8], changed: &[PixelArea], at: u64) -> TrailResult<()> {
        if rgba.len() != self.size.0 * self.size.1 * 4 {
            return Err(failed("a picture has another size"));
        }
        for PixelArea { columns, rows } in changed {
            self.picture.paint(rgba, columns.clone(), rows.clone());
        }
        self.encoding.add(&self.picture, at)
    }

    /// `picture`, of the output's size, comes on screen at `at` nanoseconds.
    pub(crate) fn write_whole(&mut self, picture: &Picture, at: u64) -> TrailResult<()> {
        let whole = PixelArea { columns: 0..self.size.0, rows: 0..self.size.1 };
        self.write(picture.pixels(), &[whole], at)
    }

    /// Closes the movie at `duration`. A sound that cannot be read, or captions that cannot be
    /// written, are left out (and logged); they never fail the video.
    pub(crate) fn finish(
        mut self,
        duration: u64,
        sound: Option<Sound>,
        time_map: Option<&VideoTimeMap>,
        captions: &[VideoCaption],
    ) -> TrailResult<()> {
        let track = self.encoding.finish()?.ok_or_else(|| failed(super::movie::NO_MEDIA))?;
        track.finish(duration);
        let folder = &self.parts.0;
        let sound = sound.and_then(|sound| {
            let Some(map) = time_map else { return Some(sound) };
            let edited = folder.join("sound.m4a");
            write_edited_sound(&sound.file, sound.start_nanoseconds, map, &edited)
                .inspect_err(|error| LOG.debug("Video export without sound", &[("error", LogValue::private(error))]))
                .ok()
                .map(|()| Sound { file: edited, start_nanoseconds: 0 })
        });
        let texts = self.parts.captions();
        let has_captions = !captions.is_empty()
            && write_captions(captions, duration, self.size, &texts)
                .inspect_err(|error| LOG.debug("Video export without captions", &[("error", LogValue::error(error))]))
                .is_ok();
        let sound = sound.as_ref().map(|it| Companion { file: &it.file, start_nanoseconds: it.start_nanoseconds });
        let captions = has_captions.then_some(Companion { file: &texts, start_nanoseconds: 0 });
        let pictures = self.parts.pictures();
        let all: Vec<Companion<'_>> = sound.into_iter().chain(captions).collect();
        let joined = join_tracks(&pictures, &all, &self.file).or_else(|error| {
            if sound.is_none() {
                return Err(error);
            }
            LOG.debug("Video export without sound", &[("error", LogValue::error(&error))]);
            let rest: Vec<Companion<'_>> = captions.into_iter().collect();
            join_tracks(&pictures, &rest, &self.file)
        });
        joined.map(|_| ()).map_err(failed)
    }
}

/// `recorded` as it is into `file`, with its sound and `captions` in a subtitle track. Captions that
/// cannot be written fail it: nothing else shows them.
pub(super) fn copy_with(
    recorded: &Path,
    sound: Option<&Sound>,
    captions: &[VideoCaption],
    duration: u64,
    size: (usize, usize),
    file: &Path,
) -> io::Result<()> {
    if sound.is_none() && captions.is_empty() {
        return std::fs::copy(recorded, file).map(|_| ());
    }
    let parts = Parts::of(file)?;
    let texts = parts.captions();
    if !captions.is_empty() {
        write_captions(captions, duration, size, &texts)?;
    }
    let sound = sound.map(|it| Companion { file: &it.file, start_nanoseconds: it.start_nanoseconds });
    let captions = (!captions.is_empty()).then_some(Companion { file: &texts, start_nanoseconds: 0 });
    let companions: Vec<Companion<'_>> = sound.into_iter().chain(captions).collect();
    join_tracks(recorded, &companions, file).map(|_| ())
}

fn write_captions(captions: &[VideoCaption], duration: u64, size: (usize, usize), file: &Path) -> io::Result<()> {
    let texts: Vec<TimedText> = timeline(captions, duration as f64 / 1e9)
        .into_iter()
        .map(|(text, start, end)| TimedText { text, milliseconds: u32::try_from(end - start).unwrap_or(0) })
        .collect();
    let side = |side: usize| u16::try_from(side).unwrap_or(u16::MAX);
    write_texts(&texts, (side(size.0), side(size.1)), file)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SIZE: (usize, usize) = (160, 96);

    #[test]
    fn video_fits_the_encoder_in_either_orientation_without_upscaling() {
        assert_eq!(video_size((2880, 2880)), (2160, 2160));
        assert_eq!(video_size((2304, 2880)), (2160, 2700));
        assert_eq!(video_size((2880, 2304)), (2700, 2160));
        assert_eq!(video_size((4320, 2160)), (3840, 1920));
        assert_eq!(video_size((1080, 2424)), (1080, 2424));
        assert_eq!(video_size((2160, 3840)), (2160, 3840));
    }

    fn gray() -> Picture {
        Picture::from_opaque(SIZE.0, SIZE.1, [128, 128, 128, 255].repeat(SIZE.0 * SIZE.1)).unwrap()
    }

    #[test]
    fn an_abandoned_movie_leaves_nothing_behind() {
        let folder = tempfile::tempdir().unwrap();
        let mut output = Output::create(&folder.path().join("video.mp4"), SIZE, 1_000_000).unwrap();
        for at in 0..3 {
            output.write_whole(&gray(), at * 100_000_000).unwrap();
        }
        drop(output);
        assert_eq!(std::fs::read_dir(folder.path()).unwrap().count(), 0);
    }

    #[test]
    fn a_picture_that_cannot_be_written_fails_the_movie() {
        let folder = tempfile::tempdir().unwrap();
        let mut output = Output::create(&folder.path().join("video.mp4"), SIZE, 1_000_000).unwrap();
        std::fs::remove_dir_all(&output.parts.0).unwrap();
        // The failure is the first picture's; it comes with one of those that follow.
        let outcome = (0..10).try_for_each(|index| output.write_whole(&gray(), index * 100_000_000));
        assert!(outcome.is_err());
        assert!(output.finish(1_000_000_000, None, None, &[]).is_err());
    }
}
