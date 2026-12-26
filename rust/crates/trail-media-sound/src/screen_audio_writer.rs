//! Owner of one recording's `audio.m4a`: takes sound from a source on the source's own thread and
//! writes it on the recording's clock, so the file lines up with the video.

use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::watch;
use tokio::time::Instant;
use trail_base::SharedClock;
use trail_logging::LogValue;
use trail_runtime::{ScreenVideoSound, ScreenVideoSoundUnavailableReason, ScreenVideoStillness, ScreenVideoTimeline};
use trail_screen_recording::{ScreenVideoSoundFiles, ScreenVideoSoundTrack};

use crate::LOG;
use crate::encoded_sound_meter::EncodedSoundMeter;
use crate::screen_audio_block::{ScreenAudioEncodedUnit, ScreenAudioPcmBlock, measure_block};
use crate::screen_audio_pipeline::{Closing, Pipeline};
use crate::screen_audio_timing::{ScreenAudioClockMap, ScreenAudioHostTime};

/// Host uptime in nanoseconds.
pub type ScreenAudioHostClock = Arc<dyn Fn() -> u64 + Send + Sync>;

/// - PCM (`append_pcm`) becomes AAC-LC 48 kHz stereo 128 kbps. A gap between blocks, or before the
///   first one, becomes silence, so the track is continuous from the recording's zero and `finish`
///   pads it to the video's end.
/// - AAC-ELD (`append_encoded`) is written as it comes, with no decode and no silence filling (the
///   iPhone's stream is continuous); the track starts where the first unit sits on the recording
///   clock.
///
/// A failure never reaches the video: the file is dropped, the cause goes to the debug log and
/// `finish` reports `Unavailable(CaptureFailed)`. A source that fails after it recorded sound calls
/// `mark_interrupted` instead: the file is kept and ends at the last sample. A source feeds one kind
/// only; the first call decides it.
///
/// Nothing is dropped silently: when the writer input is busy a block waits in a queue bounded by
/// the sound it holds (silence waits as a count, however long the gap). A refused PCM block reserves
/// its time with silence and the refusal is logged.
///
/// Safe to call from any thread; calls are serialized.
pub struct ScreenAudioWriter {
    clock_map: ScreenAudioClockMap,
    recording_clock: SharedClock,
    host_now: ScreenAudioHostClock,
    pipeline: Arc<Mutex<Pipeline>>,
    finishing: Mutex<Option<watch::Receiver<Option<ScreenVideoSound>>>>,
    stillness: Option<Arc<ScreenVideoStillness>>,
    encoded_sound: Option<EncodedSoundMeter>,
}

impl ScreenAudioWriter {
    pub const FILE_NAME: &'static str = "audio.m4a";
    pub const OUTPUT_SAMPLE_RATE: u32 = 48_000;
    pub const OUTPUT_CHANNELS: u32 = 2;
    pub const OUTPUT_BIT_RATE: u32 = 128_000;
    /// How long `finish` waits for the writer to take the backlog and the padding.
    const FLUSH_TIMEOUT: Duration = Duration::from_secs(5);
    const FLUSH_POLL: Duration = Duration::from_millis(20);

    /// `directory` is the recording's folder; `timeline`'s zero, on `clock`, is the recording's.
    /// `stillness` is told how loud each block of sound is, on the video's clock.
    pub fn new(
        directory: &Path,
        timeline: &ScreenVideoTimeline,
        clock: SharedClock,
        stillness: Option<Arc<ScreenVideoStillness>>,
    ) -> Self {
        Self {
            clock_map: ScreenAudioClockMap::new(timeline.started_at_monotonic_nanoseconds()),
            recording_clock: clock,
            host_now: Arc::new(ScreenAudioHostTime::now),
            pipeline: Arc::new(Mutex::new(Pipeline::new(directory.join(Self::FILE_NAME)))),
            finishing: Mutex::new(None),
            encoded_sound: stillness.clone().map(EncodedSoundMeter::new),
            stillness,
        }
    }

    /// The same writer reading host uptime from `host_now`.
    pub fn with_host_clock(mut self, host_now: ScreenAudioHostClock) -> Self {
        self.host_now = host_now;
        self
    }

    /// Call when attaching a source that sends PCM even for silence. If it delivers no samples, the
    /// recording ends at the previous source's last sample or reports unavailable.
    pub fn expect_pcm(&self) {
        lock(&self.pipeline).expect_pcm();
    }

    /// Appends a block of interleaved PCM.
    pub fn append_pcm(&self, block: ScreenAudioPcmBlock) {
        let offset = self.offset_for_host(block.host_nanoseconds);
        lock(&self.pipeline).append_pcm(&block, offset);
        if let Some(stillness) = &self.stillness {
            measure_block(stillness, &block, offset);
        }
    }

    /// Appends one AAC-ELD access unit.
    pub fn append_encoded(&self, unit: ScreenAudioEncodedUnit) {
        let offset = self.offset_for_host(unit.host_nanoseconds);
        lock(&self.pipeline).append_encoded(&unit, offset);
        if let Some(meter) = &self.encoded_sound {
            meter.measure(&unit, offset);
        }
    }

    /// The source cannot deliver (permission refused, OS too old): drops the file and makes `finish`
    /// report `reason`. A no-op once the writer has failed or finished.
    pub fn abandon(&self, reason: ScreenVideoSoundUnavailableReason) {
        lock(&self.pipeline).abandon(reason);
    }

    /// The source failed after it had delivered sound: stops accepting input and keeps what was
    /// written. `finish` closes the file at the last sample (no padding to the video's end) and
    /// reports `Recorded` with that duration. With nothing usable written it behaves like
    /// `abandon(CaptureFailed)`. A no-op once the writer has failed or finished.
    pub fn mark_interrupted(&self) {
        let offset = self.current_offset();
        lock(&self.pipeline).mark_interrupted(offset);
    }

    /// The recording lost its Session and may go on with another source: until `resume`, what the
    /// source being let go reports (`mark_interrupted`, `abandon`) says nothing about the video's
    /// sound.
    pub fn suspend(&self) {
        let offset = self.current_offset();
        lock(&self.pipeline).suspend(offset);
    }

    /// A new source feeds the file from here on. A PCM track takes sound again even after a source
    /// failed; the time nobody recorded becomes silence when the next block arrives.
    pub fn resume(&self) {
        let offset = self.current_offset();
        lock(&self.pipeline).resume(offset);
    }

    /// Closes the file at the video's end (nanoseconds on the recording clock, i.e. the video's
    /// duration), padding a PCM track with silence up to it. Idempotent: later calls return the
    /// first result. The file is closed even when the caller stops waiting.
    pub async fn finish(&self, end_offset_nanoseconds: u64) -> ScreenVideoSound {
        let mut result = {
            let mut finishing = lock(&self.finishing);
            finishing
                .get_or_insert_with(|| {
                    let (sender, receiver) = watch::channel(None);
                    let pipeline = self.pipeline.clone();
                    tokio::spawn(async move {
                        sender.send_replace(Some(finish_once(pipeline, end_offset_nanoseconds).await));
                    });
                    receiver
                })
                .clone()
        };
        let failed = ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed);
        match result.wait_for(Option::is_some).await {
            Ok(sound) => sound.clone().unwrap_or(failed),
            Err(error) => {
                LOG.debug("Screen audio finish ended without a result", &[("cause", LogValue::error(&error))]);
                failed
            }
        }
    }

    fn current_offset(&self) -> u64 {
        self.recording_clock.now().saturating_sub(self.clock_map.zero_nanoseconds)
    }

    fn offset_for_host(&self, host: u64) -> u64 {
        // Both clocks read together, per block (the recording clock may count sleep, the host does
        // not).
        let now_host = (self.host_now)();
        let now_recording = self.recording_clock.now();
        self.clock_map.offset(host, now_host, now_recording)
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

async fn finish_once(pipeline: Arc<Mutex<Pipeline>>, end_offset_nanoseconds: u64) -> ScreenVideoSound {
    // The padding and the backlog wait for the writer here, off the sources' threads, for a bounded
    // time.
    let deadline = Instant::now() + ScreenAudioWriter::FLUSH_TIMEOUT;
    loop {
        if lock(&pipeline).flush(end_offset_nanoseconds) {
            break;
        }
        if Instant::now() >= deadline {
            LOG.debug("Screen audio writer stayed busy at the end; closing with what it holds", &[]);
            break;
        }
        tokio::time::sleep(ScreenAudioWriter::FLUSH_POLL).await;
    }
    let closing = lock(&pipeline).begin_finish();
    match closing {
        Closing::Done(sound) => sound,
        Closing::Closing(closer) => match tokio::task::spawn_blocking(move || closer.finish_writing()).await {
            Ok(outcome) => lock(&pipeline).complete_finish(outcome, end_offset_nanoseconds),
            Err(error) => {
                LOG.debug("Screen audio file could not be closed", &[("cause", LogValue::error(&error))]);
                ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed)
            }
        },
    }
}

#[async_trait]
impl ScreenVideoSoundTrack for ScreenAudioWriter {
    fn expect_pcm(&self) {
        Self::expect_pcm(self);
    }

    fn append_pcm(&self, block: ScreenAudioPcmBlock) {
        Self::append_pcm(self, block);
    }

    fn append_encoded(&self, unit: ScreenAudioEncodedUnit) {
        Self::append_encoded(self, unit);
    }

    fn abandon(&self, reason: ScreenVideoSoundUnavailableReason) {
        Self::abandon(self, reason);
    }

    fn mark_interrupted(&self) {
        Self::mark_interrupted(self);
    }

    fn suspend(&self) {
        Self::suspend(self);
    }

    fn resume(&self) {
        Self::resume(self);
    }

    async fn finish(&self, end_offset_nanoseconds: u64) -> ScreenVideoSound {
        Self::finish(self, end_offset_nanoseconds).await
    }
}

/// Makes the sound files of every platform's recordings.
#[derive(Debug, Clone, Copy, Default)]
pub struct ScreenAudioWriters;

impl ScreenVideoSoundFiles for ScreenAudioWriters {
    fn host_nanoseconds(&self) -> u64 {
        ScreenAudioHostTime::now()
    }

    fn make(
        &self,
        directory: &Path,
        timeline: Arc<ScreenVideoTimeline>,
        clock: SharedClock,
        stillness: Arc<ScreenVideoStillness>,
    ) -> Arc<dyn ScreenVideoSoundTrack> {
        Arc::new(ScreenAudioWriter::new(directory, &timeline, clock, Some(stillness)))
    }
}

#[cfg(test)]
#[path = "screen_audio_writer_tests.rs"]
mod tests;
