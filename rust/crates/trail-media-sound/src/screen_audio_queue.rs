//! What a sound file's input has not taken yet, in order.

use std::collections::VecDeque;
use std::ops::Range;

use trail_logging::LogValue;

use crate::LOG;
use crate::native::{AudioFile, AudioFormat, AudioSample, SoundError};
use crate::screen_audio_losses::ScreenAudioLosses;
use crate::screen_audio_writer::ScreenAudioWriter;

/// One silence buffer handed to the input covers up to this much of a gap (1 s).
const SILENCE_CHUNK_FRAMES: u64 = ScreenAudioWriter::OUTPUT_SAMPLE_RATE as u64;

enum Entry {
    Buffer {
        sample: AudioSample,
        frames: Range<u64>,
    },
    /// `frames` of silence whose first frame sits at `start_frame` on the track.
    Silence {
        start_frame: u64,
        frames: u64,
    },
}

/// Sound waits as sample buffers, bounded by `max_frames`; silence waits as a frame count and
/// becomes buffers only when the input takes them, so a gap of any length never fills the queue and
/// never pushes sound out of it.
pub(crate) struct OutputQueue {
    pub file: AudioFile,
    /// Cap on the sound frames that may wait; silence does not count.
    max_frames: u64,
    /// The format silence buffers are made in; `None` for a track that never carries silence.
    silence_format: Option<AudioFormat>,
    waiting: VecDeque<Entry>,
    waiting_sound_frames: u64,
    overflow_logged: bool,
    pub appended_source_buffer: bool,
    pub appended_end_frame: u64,
    pub losses: ScreenAudioLosses,
}

impl OutputQueue {
    pub fn new(
        file: AudioFile,
        max_frames: u64,
        losses: ScreenAudioLosses,
        silence_format: Option<AudioFormat>,
    ) -> Self {
        Self {
            file,
            max_frames,
            silence_format,
            waiting: VecDeque::new(),
            waiting_sound_frames: 0,
            overflow_logged: false,
            appended_source_buffer: false,
            appended_end_frame: 0,
            losses,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.waiting.is_empty()
    }

    pub fn has_source_buffer(&self) -> bool {
        self.appended_source_buffer || self.waiting_sound_frames > 0
    }

    /// Hands the oldest waiting entries to the input while it takes them. A silence entry goes over
    /// in `SILENCE_CHUNK_FRAMES` pieces, so a long gap never becomes one huge buffer.
    pub fn drain(&mut self) -> Result<(), SoundError> {
        while !self.waiting.is_empty() && self.file.is_ready() {
            match self.waiting.pop_front() {
                Some(Entry::Buffer { sample, frames }) => {
                    if let Err(error) = self.append(&sample, frames.end) {
                        self.waiting.push_front(Entry::Buffer { sample, frames });
                        return Err(error);
                    }
                    self.appended_source_buffer = true;
                    self.waiting_sound_frames -= frames.end - frames.start;
                }
                Some(Entry::Silence { start_frame, frames }) => {
                    let chunk = frames.min(SILENCE_CHUNK_FRAMES);
                    let silence = self.silence(start_frame, chunk)?;
                    self.append(&silence, start_frame + chunk)?;
                    if chunk < frames {
                        self.waiting
                            .push_front(Entry::Silence { start_frame: start_frame + chunk, frames: frames - chunk });
                    }
                }
                None => break,
            }
        }
        Ok(())
    }

    /// Appends the buffer, or queues it behind the waiting entries. False only when the sound
    /// waiting already fills the queue: the caller then does not count the buffer as written.
    pub fn offer(&mut self, sample: AudioSample, frames: Range<u64>, kind: &'static str) -> Result<bool, SoundError> {
        self.drain()?;
        if self.waiting.is_empty() && self.file.is_ready() {
            self.append(&sample, frames.end)?;
            self.appended_source_buffer = true;
            self.losses.accepted(frames);
            return Ok(true);
        }
        let count = frames.end - frames.start;
        if self.waiting_sound_frames + count > self.max_frames {
            if !self.overflow_logged {
                self.overflow_logged = true;
                LOG.error(
                    "Screen audio writer stayed busy past its queue; sound is being dropped",
                    &[("kind", LogValue::public(kind)), ("queuedFrames", LogValue::public(self.waiting_sound_frames))],
                );
            }
            self.losses.dropped(frames);
            return Ok(false);
        }
        self.waiting.push_back(Entry::Buffer { sample, frames: frames.clone() });
        self.waiting_sound_frames += count;
        self.losses.accepted(frames);
        Ok(true)
    }

    /// Once flushing stops, only buffers already accepted by the writer are in the file.
    pub fn finish(&mut self) -> Result<(), SoundError> {
        self.drain()?;
        for entry in self.waiting.drain(..) {
            if let Entry::Buffer { frames, .. } = entry {
                self.losses.dropped(frames);
            }
        }
        self.waiting_sound_frames = 0;
        Ok(())
    }

    /// Queues `frames` of silence starting at `start_frame` on the track. Always accepted: silence
    /// costs no memory until the input takes it.
    pub fn offer_silence(&mut self, start_frame: u64, frames: u64) -> Result<(), SoundError> {
        if frames == 0 {
            return Ok(());
        }
        if self.silence_format.is_none() {
            return Err(no_silence_format());
        }
        match self.waiting.back_mut() {
            Some(Entry::Silence { start_frame: last_start, frames: last_frames })
                if *last_start + *last_frames == start_frame =>
            {
                *last_frames += frames;
            }
            _ => self.waiting.push_back(Entry::Silence { start_frame, frames }),
        }
        self.drain()
    }

    fn append(&mut self, sample: &AudioSample, end_frame: u64) -> Result<(), SoundError> {
        self.file.append(sample)?;
        self.appended_end_frame = end_frame;
        Ok(())
    }

    fn silence(&self, start_frame: u64, frames: u64) -> Result<AudioSample, SoundError> {
        let Some(format) = &self.silence_format else { return Err(no_silence_format()) };
        let channels = ScreenAudioWriter::OUTPUT_CHANNELS as usize;
        let samples = vec![0.0_f32; frames as usize * channels];
        AudioSample::pcm(format, &samples, channels, start_frame, ScreenAudioWriter::OUTPUT_SAMPLE_RATE)
    }
}

fn no_silence_format() -> SoundError {
    SoundError::new("silence offered to a track that has no PCM format")
}
