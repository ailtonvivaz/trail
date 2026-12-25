//! A movie's pictures being encoded on a thread of their own, while the next ones are drawn.

use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use trail_base::TrailResult;
use trail_h264::{FilePicture, H264FileEncoder};
use trail_logging::LogValue;
use trail_screen_recording::EncodedScreenVideoTrack;
use trail_stream::ScreenStreamCodec;

use super::output::failed;
use crate::LOG;

/// How many pictures wait for the encoder: one more would take its memory and win nothing.
const AHEAD: usize = 2;

struct Job {
    picture: FilePicture,
    /// When it comes on screen, in nanoseconds.
    at: u64,
}

pub(super) struct Encoding {
    /// `None` once there are no more pictures.
    jobs: Option<Sender<Job>>,
    /// Encoded pictures, for the next ones to be copied to.
    spare: Receiver<FilePicture>,
    /// It leaves the movie, unless there was no picture.
    thread: Option<JoinHandle<TrailResult<Option<EncodedScreenVideoTrack>>>>,
}

impl Encoding {
    /// Writes the encoded pictures to `file`.
    pub(super) fn start(encoder: H264FileEncoder, file: PathBuf) -> TrailResult<Self> {
        let (jobs, received) = channel();
        let (free, spare) = channel();
        let run = move || {
            for _ in 0..AHEAD {
                give_back(&free, FilePicture::default());
            }
            encode(encoder, &file, &received, &free)
        };
        let thread = std::thread::Builder::new().name("video-export".to_owned()).spawn(run).map_err(failed)?;
        Ok(Self { jobs: Some(jobs), spare, thread: Some(thread) })
    }

    /// Adds `picture`, which comes on screen at `at` nanoseconds, once the encoder is near. The
    /// error may be that of a picture before it.
    pub(super) fn add(&mut self, picture: &FilePicture, at: u64) -> TrailResult<()> {
        if let (Ok(mut copy), Some(jobs)) = (self.spare.recv(), &self.jobs) {
            copy.clone_from(picture);
            if jobs.send(Job { picture: copy, at }).is_ok() {
                return Ok(());
            }
        }
        // The thread left before it was told to: it failed.
        self.finish().and_then(|_| Err(failed("the encoder stopped")))
    }

    /// Waits until every picture is encoded. The movie they are in; `None` when there was none.
    pub(super) fn finish(&mut self) -> TrailResult<Option<EncodedScreenVideoTrack>> {
        self.jobs = None;
        match self.thread.take().map(JoinHandle::join) {
            Some(Ok(outcome)) => outcome,
            Some(Err(_)) | None => Err(failed("the encoder stopped")),
        }
    }
}

impl Drop for Encoding {
    /// Leaves no thread writing to a folder that is about to go.
    fn drop(&mut self) {
        if self.thread.is_some()
            && let Err(error) = self.finish()
        {
            LOG.debug("Abandoned video export failed", &[("error", LogValue::error(&error))]);
        }
    }
}

/// Nobody takes it once the export is over.
fn give_back(free: &Sender<FilePicture>, picture: FilePicture) {
    let _ = free.send(picture);
}

fn encode(
    mut encoder: H264FileEncoder,
    file: &Path,
    jobs: &Receiver<Job>,
    free: &Sender<FilePicture>,
) -> TrailResult<Option<EncodedScreenVideoTrack>> {
    let mut track = None;
    let (mut pictures, mut busy) = (0u64, Duration::ZERO);
    while let Ok(Job { mut picture, at }) = jobs.recv() {
        let started = Instant::now();
        let encoded = encoder.encode(&mut picture, at)?;
        give_back(free, picture);
        let track = match &mut track {
            Some(track) => track,
            None => {
                // The first picture carries the decoder's configuration.
                let configuration = encoded.configuration.ok_or_else(|| failed("the first picture is not a key"))?;
                let codec = ScreenStreamCodec::H264;
                track.insert(EncodedScreenVideoTrack::new(file.to_path_buf(), codec, configuration, None, 0, None)?)
            }
        };
        track.append(encoded.payload, encoded.is_keyframe, at).map_or(Ok(()), Err)?;
        pictures += 1;
        busy += started.elapsed();
    }
    LOG.debug(
        "Video pictures encoded",
        &[
            ("pictures", LogValue::public(pictures)),
            ("milliseconds", LogValue::public(u64::try_from(busy.as_millis()).unwrap_or(u64::MAX))),
        ],
    );
    Ok(track)
}
