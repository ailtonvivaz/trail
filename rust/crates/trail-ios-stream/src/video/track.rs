//! One panel of a video: the panel's frames as its native buffer lies (no turn, a size that never
//! changes), HEVC on the hardware encoder, written as a fragmented MP4 so nothing piles up in
//! memory and a crash leaves the file readable up to its last fragment. The simulator only draws
//! on damage, so the track is variable frame rate: a still screen costs nothing.
//!
//! Memory stays flat: a small pool of 4:2:0 buffers, at most `MAXIMUM_IN_FLIGHT` frames inside the
//! encoder, and a frame that arrives while the encoder is full replaces the one waiting (the
//! skipped ones are counted, never queued).
//!
//! Each picture is compared with the one before it as it goes to the encoder; one that differs, or
//! one that could not be compared, is reported to `stillness`.
//!
//! `append` runs on the media queue given at creation.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use bytes::Bytes;
use trail_base::TrailResult;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::ScreenVideoStillness;
use trail_screen_recording::EncodedScreenVideoTrack;
use trail_stream::ScreenStreamCodec;

use crate::native::{HevcEncoder, HevcSample, YuvBuffer};
use crate::stream::{CallbackQueue, IosSimulatorFramebuffer};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct IosSimulatorVideoTrackStatistics {
    pub received_frames: u64,
    pub encoded_frames: u64,
    pub written_frames: u64,
    /// Frames replaced while the encoder was busy, or refused by the writer.
    pub skipped_frames: u64,
    pub written_bytes: u64,
}

pub const MAXIMUM_IN_FLIGHT: usize = 2;

#[derive(Default)]
struct State {
    in_flight: usize,
    pending: Option<IosSimulatorFramebuffer>,
    /// The last picture handed to the encoder, and when it shows.
    last: Option<(YuvBuffer, u64)>,
    writer: Option<EncodedScreenVideoTrack>,
    failed: bool,
    finished: bool,
    statistics: IosSimulatorVideoTrackStatistics,
}

pub struct IosSimulatorVideoTrack {
    path: PathBuf,
    pub width: usize,
    pub height: usize,
    start_nanoseconds: u64,
    media_queue: CallbackQueue,
    encoder: HevcEncoder,
    stillness: Arc<ScreenVideoStillness>,
    state: Mutex<State>,
}

impl IosSimulatorVideoTrack {
    pub fn new(
        path: PathBuf,
        width: usize,
        height: usize,
        start_nanoseconds: u64,
        media_queue: CallbackQueue,
        stillness: Arc<ScreenVideoStillness>,
    ) -> TrailResult<Arc<Self>> {
        let encoder = HevcEncoder::new(width, height, MAXIMUM_IN_FLIGHT + 1)?;
        Ok(Arc::new(Self {
            path,
            width,
            height,
            start_nanoseconds,
            media_queue,
            encoder,
            stillness,
            state: Mutex::default(),
        }))
    }

    pub fn path(&self) -> &std::path::Path {
        &self.path
    }

    pub fn statistics(&self) -> IosSimulatorVideoTrackStatistics {
        self.lock().statistics
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Hands the frame to the encoder, or keeps it as the next one while the encoder is full.
    pub fn append(self: &Arc<Self>, frame: &IosSimulatorFramebuffer) {
        let (admitted, replaced) = {
            let mut state = self.lock();
            if state.failed || state.finished {
                return;
            }
            state.statistics.received_frames += 1;
            if state.in_flight < MAXIMUM_IN_FLIGHT {
                state.in_flight += 1;
                (true, None)
            } else {
                let replaced = state.pending.replace(frame.clone());
                if replaced.is_some() {
                    state.statistics.skipped_frames += 1;
                }
                (false, replaced)
            }
        };
        // A picture nobody compared may have differed.
        if let Some(replaced) = replaced {
            self.stillness.picture_changed(self.video_time(&replaced));
        }
        if admitted {
            self.encode(frame);
        }
    }

    /// Drains the encoder and closes the file at `stop_nanoseconds`: the last picture lasts until
    /// then, however long the screen stayed still. Blocks; never call it on the media queue.
    pub fn finish(&self, stop_nanoseconds: u64) -> IosSimulatorVideoTrackStatistics {
        self.media_queue.exec_sync(|| {
            let mut state = self.lock();
            state.finished = true;
            state.pending = None;
        });
        self.encoder.finish();
        let writer = self.lock().writer.take();
        let written = writer.map(|writer| writer.finish(stop_nanoseconds));
        let mut state = self.lock();
        if let Some(written) = written {
            state.statistics.written_frames = written.written_frames;
            state.statistics.skipped_frames += written.skipped_frames;
            state.statistics.written_bytes = written.written_bytes;
        }
        state.statistics
    }

    fn video_time(&self, frame: &IosSimulatorFramebuffer) -> u64 {
        frame.captured_at_monotonic_nanoseconds.saturating_sub(self.start_nanoseconds)
    }

    fn convert(&self, frame: &IosSimulatorFramebuffer) -> TrailResult<YuvBuffer> {
        if frame.width != self.width || frame.height != self.height {
            return Err(trail_base::TrailError::new(
                trail_base::TrailErrorCode::HostTransportUnavailable,
                "The panel's framebuffer changed size during the video.",
            )
            .detail("size", format!("{}x{}", frame.width, frame.height)));
        }
        self.encoder.convert(&frame.surface)
    }

    fn encode(self: &Arc<Self>, frame: &IosSimulatorFramebuffer) {
        let buffer = match self.convert(frame) {
            Ok(buffer) => buffer,
            Err(error) => {
                self.stillness.picture_changed(self.video_time(frame));
                LOG.debug("Video frame could not be copied", &[("cause", LogValue::error(&error))]);
                self.complete_one();
                return;
            }
        };
        let time = self.video_time(frame);
        let previous = {
            let mut state = self.lock();
            // Two damage callbacks can land on the same instant; the later picture wins.
            if state.last.as_ref().is_some_and(|(_, last)| time <= *last) {
                None
            } else {
                Some(state.last.replace((buffer.clone(), time)))
            }
        };
        let Some(previous) = previous else {
            self.stillness.picture_changed(time);
            self.complete_one();
            return;
        };
        // Both pool buffers are never written again; comparing outside the lock leaves the
        // encoder's output callback free.
        if previous.is_none_or(|(previous, _)| !previous.identical_pixels(&buffer)) {
            self.stillness.picture_changed(time);
        }
        let track: Weak<Self> = Arc::downgrade(self);
        let status = self.encoder.encode(
            &buffer,
            time,
            Arc::new(move |result| {
                if let Some(track) = track.upgrade() {
                    track.encoded(result, time);
                }
            }),
        );
        if status != 0 {
            self.stillness.picture_changed(time);
            LOG.debug("Video frame was refused by the encoder", &[("osStatus", LogValue::public(status))]);
            self.complete_one();
        }
    }

    /// Runs on VideoToolbox's output thread.
    fn encoded(self: Arc<Self>, result: Result<HevcSample, i32>, time: u64) {
        match result {
            Ok(sample) => self.write(sample, time),
            Err(status) => LOG.debug("Video frame failed to encode", &[("osStatus", LogValue::public(status))]),
        }
        let queue = self.media_queue.clone();
        queue.exec_async(move || self.complete_one());
    }

    fn write(&self, sample: HevcSample, time: u64) {
        let mut state = self.lock();
        state.statistics.encoded_frames += 1;
        if state.failed {
            return;
        }
        if state.writer.is_none() {
            // The writer starts on the first encoded sample: it needs its format. The video's
            // zero is the recording's start, not the first drawing.
            let writer = EncodedScreenVideoTrack::new(
                self.path.clone(),
                ScreenStreamCodec::Hevc,
                Bytes::from(sample.configuration.unwrap_or_default()),
                None,
                self.start_nanoseconds,
                None,
            );
            match writer {
                Ok(writer) => state.writer = Some(writer),
                Err(error) => {
                    state.failed = true;
                    LOG.debug("Video writer could not start", &[("cause", LogValue::error(&error))]);
                    return;
                }
            }
        }
        let captured_at = self.start_nanoseconds.saturating_add(time);
        let error = state
            .writer
            .as_mut()
            .and_then(|writer| writer.append(Bytes::from(sample.payload), sample.is_sync, captured_at));
        if let Some(error) = error {
            state.statistics.skipped_frames += 1;
            state.failed = true;
            LOG.debug("Video writer failed", &[("cause", LogValue::error(&error))]);
        }
    }

    fn complete_one(self: &Arc<Self>) {
        let next = {
            let mut state = self.lock();
            state.in_flight = state.in_flight.saturating_sub(1);
            let next = if state.finished { None } else { state.pending.take() };
            if next.is_some() {
                state.in_flight += 1;
            }
            next
        };
        if let Some(next) = next {
            self.encode(&next);
        }
    }
}
