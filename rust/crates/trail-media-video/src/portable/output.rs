//! An exported MP4 being written: H.264 pictures that stay until the next one, the recording's
//! sound and the captions as subtitles.

use std::io;
use std::path::{Path, PathBuf};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_h264::H264FileEncoder;
use trail_logging::LogValue;
use trail_media_drawing::{Picture, VideoCaption};
use trail_media_sound::write_edited_sound;
use trail_runtime::VideoTimeMap;
use trail_screen_recording::{Companion, EncodedScreenVideoTrack, TimedText, join_tracks, write_texts};
use trail_stream::ScreenStreamCodec;

use crate::LOG;
use crate::caption_timeline::timeline;

/// The recording's sound file and where its first sample plays.
pub(crate) struct Sound {
    pub file: PathBuf,
    pub start_nanoseconds: u64,
}

/// The files a movie is put together from, gone with it.
struct Parts(PathBuf);

impl Drop for Parts {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0) {
            LOG.debug("Export parts not removed", &[("error", LogValue::error(&error))]);
        }
    }
}

pub(crate) struct Output {
    file: PathBuf,
    parts: Parts,
    size: (usize, usize),
    encoder: H264FileEncoder,
    /// Opened by the first picture, which carries the decoder's configuration.
    track: Option<EncodedScreenVideoTrack>,
}

fn failed(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The export file could not be written.")
        .detail("cause", cause.to_string())
}

impl Output {
    /// `size` has even sides.
    pub(crate) fn create(file: &Path, size: (usize, usize), bit_rate: usize) -> TrailResult<Self> {
        let encoder = H264FileEncoder::open(size, bit_rate)?;
        let name = file.file_name().unwrap_or_default().to_string_lossy();
        let folder = file.with_file_name(format!(".{name}.parts"));
        std::fs::create_dir_all(&folder).map_err(failed)?;
        Ok(Self { file: file.to_path_buf(), parts: Parts(folder), size, encoder, track: None })
    }

    /// `picture`, of the output's size, comes on screen at `at` nanoseconds.
    pub(crate) fn write(&mut self, picture: &Picture, at: u64) -> TrailResult<()> {
        if (picture.width(), picture.height()) != self.size {
            return Err(failed("a picture has another size"));
        }
        let encoded = self.encoder.encode(picture.pixels(), at)?;
        let track = match &mut self.track {
            Some(track) => track,
            None => {
                let configuration = encoded.configuration.ok_or_else(|| failed("the first picture is not a key"))?;
                let path = self.parts.0.join("pictures.mp4");
                self.track.insert(EncodedScreenVideoTrack::new(
                    path,
                    ScreenStreamCodec::H264,
                    configuration,
                    None,
                    0,
                    None,
                )?)
            }
        };
        track.append(encoded.payload, encoded.is_keyframe, at).map_or(Ok(()), Err)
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
        let track = self.track.take().ok_or_else(|| failed(super::movie::NO_MEDIA))?;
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
        let texts = folder.join("captions.mp4");
        let has_captions = !captions.is_empty()
            && write_captions(captions, duration, self.size, &texts)
                .inspect_err(|error| LOG.debug("Video export without captions", &[("error", LogValue::error(error))]))
                .is_ok();
        let sound = sound.as_ref().map(|it| Companion { file: &it.file, start_nanoseconds: it.start_nanoseconds });
        let captions = has_captions.then_some(Companion { file: &texts, start_nanoseconds: 0 });
        let pictures = folder.join("pictures.mp4");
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

fn write_captions(captions: &[VideoCaption], duration: u64, size: (usize, usize), file: &Path) -> io::Result<()> {
    let texts: Vec<TimedText> = timeline(captions, duration as f64 / 1e9)
        .into_iter()
        .map(|(text, start, end)| TimedText { text, milliseconds: u32::try_from(end - start).unwrap_or(0) })
        .collect();
    let side = |side: usize| u16::try_from(side).unwrap_or(u16::MAX);
    write_texts(&texts, (side(size.0), side(size.1)), file)
}
