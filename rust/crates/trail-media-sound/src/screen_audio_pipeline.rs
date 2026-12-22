//! The state of a sound file while it is written, always used under the owner's mutex.

use std::io::ErrorKind;
use std::path::PathBuf;

use trail_logging::LogValue;
use trail_runtime::{ScreenAudioCodec, ScreenAudioTrack, ScreenVideoSound, ScreenVideoSoundUnavailableReason};

use crate::LOG;
use crate::native::{AudioFile, AudioFileCloser, AudioFormat, AudioSample, CloseOutcome, PcmConverter, SoundError};
use crate::screen_audio_block::{
    ScreenAudioEncodedUnit, ScreenAudioMagicCookie, ScreenAudioPcmBlock, ScreenAudioSampleFormat,
    direct_stereo_samples, frame_count,
};
use crate::screen_audio_losses::{ScreenAudioLosses, ScreenAudioPcmSource};
use crate::screen_audio_queue::OutputQueue;
use crate::screen_audio_timing::ScreenAudioGapPlanner;
use crate::screen_audio_writer::ScreenAudioWriter;

const RATE: u32 = ScreenAudioWriter::OUTPUT_SAMPLE_RATE;
const CHANNELS: u32 = ScreenAudioWriter::OUTPUT_CHANNELS;
/// Sound that may wait for a busy writer: 30 s of PCM, 1500 AAC-ELD packets (30 s at 480 frames).
/// Silence waits as a count and is not part of it.
const MAX_QUEUED_FRAMES: u64 = RATE as u64 * 30;
const MAX_QUEUED_PACKETS: u64 = 1_500;

type ConverterKey = (ScreenAudioSampleFormat, u32, u32);

struct PcmTrack {
    format: AudioFormat,
    queue: OutputQueue,
    planner: ScreenAudioGapPlanner,
    converter: Option<(ConverterKey, PcmConverter)>,
}

impl PcmTrack {
    /// Converts to Float32 interleaved 48 kHz stereo.
    fn convert(&mut self, block: &ScreenAudioPcmBlock) -> Result<Vec<f32>, SoundError> {
        let frames = frame_count(block);
        if frames == 0 || block.channels == 0 || block.sample_rate == 0 {
            return Ok(Vec::new());
        }
        if let Some(samples) = direct_stereo_samples(block) {
            return Ok(samples);
        }
        let key = (block.format, block.sample_rate, block.channels);
        if self.converter.as_ref().is_none_or(|(known, _)| *known != key) {
            let converter = PcmConverter::new(
                block.format == ScreenAudioSampleFormat::Float32,
                block.sample_rate,
                block.channels,
                RATE,
                CHANNELS,
            )?;
            self.converter = Some((key, converter));
        }
        let Some((_, converter)) = self.converter.as_mut() else {
            return Err(SoundError::new("could not allocate the input buffer"));
        };
        let bytes = frames * block.format.bytes_per_sample() * block.channels as usize;
        converter.convert(&block.samples[..bytes], frames)
    }

    /// Queues `frames` of silence at the track's current end. Always taken (silence waits as a
    /// count), so the planner moves past it at once and the next block lands at its own time.
    fn write_silence(&mut self, frames: u64) -> Result<(), SoundError> {
        if frames == 0 {
            return Ok(());
        }
        self.queue.offer_silence(self.planner.frames_written(), frames)?;
        self.planner.did_write(frames);
        Ok(())
    }

    /// Only source samples count as received, even when silence takes their place on the clock.
    fn write_sound(&mut self, samples: &[f32]) -> Result<(), SoundError> {
        let frames = (samples.len() / CHANNELS as usize) as u64;
        if frames == 0 {
            return Ok(());
        }
        let start = self.planner.frames_written();
        let sample = AudioSample::pcm(&self.format, samples, CHANNELS as usize, start, RATE)?;
        if !self.queue.offer(sample, start..start + frames, "pcm")? {
            // Even a dropped block shorter than the jitter tolerance has a place on the clock.
            return self.write_silence(frames);
        }
        self.planner.did_write(frames);
        Ok(())
    }

    fn write_block(&mut self, block: &ScreenAudioPcmBlock, offset_nanoseconds: u64) -> Result<(), SoundError> {
        let samples = self.convert(block)?;
        if samples.is_empty() {
            return Ok(());
        }
        self.write_silence(self.planner.silence_frames(offset_nanoseconds))?;
        self.write_sound(&samples)
    }

    /// Moves the backlog into the file and writes the padding; whether all of it is in.
    fn flush(&mut self, interrupted: bool, end_offset_nanoseconds: u64) -> Result<bool, SoundError> {
        self.queue.drain()?;
        let needs_padding = !interrupted && self.queue.losses.pcm_source() != ScreenAudioPcmSource::Waiting;
        if needs_padding {
            self.write_silence(self.planner.padding_frames(end_offset_nanoseconds))?;
            self.queue.drain()?;
        }
        let padded = !needs_padding || self.planner.padding_frames(end_offset_nanoseconds) == 0;
        Ok(padded && self.queue.is_empty())
    }
}

struct EncodedTrack {
    format: AudioFormat,
    start_nanoseconds: u64,
    sample_rate: u32,
    channels: u32,
    frames_per_packet: u64,
    queue: OutputQueue,
    packets: u64,
}

impl EncodedTrack {
    fn write(&mut self, unit: &ScreenAudioEncodedUnit) -> Result<(), SoundError> {
        let start = self.packets * self.frames_per_packet;
        let sample = AudioSample::packet(&self.format, &unit.payload, start, self.sample_rate)?;
        // A packet the full queue cannot hold still takes its place on the clock (the stream has no
        // gap filling).
        self.packets += 1;
        self.queue.offer(sample, start..start + self.frames_per_packet, "aac-eld")?;
        Ok(())
    }
}

enum Mode {
    Idle,
    Pcm(PcmTrack),
    Encoded(EncodedTrack),
    Closing(Box<ClosingTrack>),
    Ended(ScreenVideoSound),
}

/// The track of a file being closed.
enum ClosingTrack {
    Pcm(PcmTrack),
    Encoded(EncodedTrack),
}

pub(crate) enum Closing {
    Done(ScreenVideoSound),
    Closing(AudioFileCloser),
}

pub(crate) struct Pipeline {
    path: PathBuf,
    mode: Mode,
    /// A Session can end before a block opens the PCM track.
    pending_pcm_losses: ScreenAudioLosses,
    /// Set by `mark_interrupted`: no more input, and the file ends at the last sample.
    interrupted: bool,
    /// Between two recordings of the same video (`suspend`).
    suspended: bool,
}

impl Pipeline {
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            mode: Mode::Idle,
            pending_pcm_losses: ScreenAudioLosses::new(RATE),
            interrupted: false,
            suspended: false,
        }
    }

    pub fn expect_pcm(&mut self) {
        match &mut self.mode {
            Mode::Idle => self.pending_pcm_losses.expect_pcm(),
            Mode::Pcm(track) => track.queue.losses.expect_pcm(),
            Mode::Encoded(_) | Mode::Closing(_) | Mode::Ended(_) => {}
        }
    }

    pub fn append_pcm(&mut self, block: &ScreenAudioPcmBlock, offset_nanoseconds: u64) {
        if self.interrupted {
            return;
        }
        if let Err(error) = self.try_append_pcm(block, offset_nanoseconds) {
            self.fail("append-pcm", &error);
        }
    }

    fn try_append_pcm(&mut self, block: &ScreenAudioPcmBlock, offset_nanoseconds: u64) -> Result<(), SoundError> {
        if matches!(self.mode, Mode::Idle) {
            self.mode = Mode::Pcm(self.open_pcm()?);
        }
        match &mut self.mode {
            Mode::Pcm(track) => track.write_block(block, offset_nanoseconds),
            Mode::Encoded(_) => Err(SoundError::new("a PCM block arrived on an encoded track")),
            Mode::Idle | Mode::Closing(_) | Mode::Ended(_) => Ok(()),
        }
    }

    fn open_pcm(&self) -> Result<PcmTrack, SoundError> {
        let format = AudioFormat::linear_pcm(RATE, CHANNELS)?;
        self.remove_file("open");
        let file = AudioFile::aac(&self.path, &format, RATE, CHANNELS, ScreenAudioWriter::OUTPUT_BIT_RATE)?;
        let queue = OutputQueue::new(file, MAX_QUEUED_FRAMES, self.pending_pcm_losses.clone(), Some(format.clone()));
        Ok(PcmTrack { format, queue, planner: ScreenAudioGapPlanner::new(RATE), converter: None })
    }

    pub fn append_encoded(&mut self, unit: &ScreenAudioEncodedUnit, offset_nanoseconds: u64) {
        if self.interrupted {
            return;
        }
        if let Err(error) = self.try_append_encoded(unit, offset_nanoseconds) {
            self.fail("append-encoded", &error);
        }
    }

    fn try_append_encoded(&mut self, unit: &ScreenAudioEncodedUnit, offset_nanoseconds: u64) -> Result<(), SoundError> {
        if matches!(self.mode, Mode::Idle) {
            self.mode = Mode::Encoded(self.open_encoded(unit, offset_nanoseconds)?);
        }
        match &mut self.mode {
            Mode::Encoded(track) => track.write(unit),
            Mode::Pcm(_) => Err(SoundError::new("an encoded unit arrived on a PCM track")),
            Mode::Idle | Mode::Closing(_) | Mode::Ended(_) => Ok(()),
        }
    }

    fn open_encoded(&self, unit: &ScreenAudioEncodedUnit, start_nanoseconds: u64) -> Result<EncodedTrack, SoundError> {
        let cookie = ScreenAudioMagicCookie::esds(&unit.audio_specific_config);
        let format = AudioFormat::aac_eld(unit.sample_rate, unit.channels, unit.frames_per_packet, &cookie)?;
        self.remove_file("open");
        let file = AudioFile::passthrough(&self.path, &format)?;
        let frames_per_packet = u64::from(unit.frames_per_packet);
        let queue = OutputQueue::new(
            file,
            MAX_QUEUED_PACKETS * frames_per_packet,
            ScreenAudioLosses::starting_at(unit.sample_rate, start_nanoseconds),
            None,
        );
        Ok(EncodedTrack {
            format,
            start_nanoseconds,
            sample_rate: unit.sample_rate,
            channels: unit.channels,
            frames_per_packet,
            queue,
            packets: 0,
        })
    }

    pub fn suspend(&mut self, offset: u64) {
        self.suspended = true;
        match &mut self.mode {
            Mode::Idle => self.pending_pcm_losses.interrupt(offset),
            Mode::Pcm(track) => track.queue.losses.interrupt(offset),
            Mode::Encoded(track) => track.queue.losses.interrupt(offset),
            Mode::Closing(_) | Mode::Ended(_) => {}
        }
    }

    pub fn resume(&mut self, offset: u64) {
        self.suspended = false;
        // An encoded track has no silence to keep it on the clock, so what failed there stays ended.
        match &mut self.mode {
            Mode::Idle => self.pending_pcm_losses.resume(offset),
            Mode::Pcm(track) => track.queue.losses.resume(offset),
            Mode::Encoded(_) | Mode::Closing(_) | Mode::Ended(_) => return,
        }
        self.interrupted = false;
    }

    pub fn abandon(&mut self, reason: ScreenVideoSoundUnavailableReason) {
        if self.suspended || matches!(self.mode, Mode::Closing(_) | Mode::Ended(_)) {
            return;
        }
        self.cancel_file();
        self.remove_file("abandon");
        self.mode = Mode::Ended(ScreenVideoSound::Unavailable(reason));
    }

    pub fn mark_interrupted(&mut self, offset: u64) {
        if self.suspended {
            return;
        }
        match &mut self.mode {
            Mode::Closing(_) | Mode::Ended(_) => return,
            Mode::Idle => self.pending_pcm_losses.interrupt(offset),
            Mode::Pcm(track) => track.queue.losses.interrupt(offset),
            Mode::Encoded(track) => {
                if !track.queue.has_source_buffer() {
                    self.abandon(ScreenVideoSoundUnavailableReason::CaptureFailed);
                    return;
                }
                track.queue.losses.interrupt(offset);
            }
        }
        self.interrupted = true;
        LOG.debug("Screen audio source failed mid-recording; keeping what was written", &[]);
    }

    /// Moves the backlog into the writer and writes the padding. False while the writer is busy.
    pub fn flush(&mut self, end_offset_nanoseconds: u64) -> bool {
        if matches!(self.mode, Mode::Idle) {
            // Only a sparse tap can be silent for the entire video without delivering samples.
            if self.interrupted || !self.pending_pcm_losses.permits_silence_only() || end_offset_nanoseconds == 0 {
                return true;
            }
            match self.open_pcm() {
                Ok(track) => self.mode = Mode::Pcm(track),
                Err(error) => {
                    self.fail("open-silent", &error);
                    return true;
                }
            }
        }
        let interrupted = self.interrupted;
        let flushed = match &mut self.mode {
            Mode::Pcm(track) => track.flush(interrupted, end_offset_nanoseconds),
            Mode::Encoded(track) => track.queue.drain().map(|()| track.queue.is_empty()),
            Mode::Idle | Mode::Closing(_) | Mode::Ended(_) => Ok(true),
        };
        flushed.unwrap_or_else(|error| {
            self.fail("flush", &error);
            true
        })
    }

    /// Marks the input finished and hands the file over to be closed outside the lock.
    pub fn begin_finish(&mut self) -> Closing {
        match &mut self.mode {
            Mode::Ended(sound) => Closing::Done(sound.clone()),
            Mode::Closing(_) => Closing::Done(capture_failed()),
            Mode::Idle => {
                LOG.debug("Screen audio ended without any source samples or padding", &[]);
                Closing::Done(self.finalize(capture_failed()))
            }
            Mode::Pcm(track) => {
                // `flush` did this already; what is left here is what the bounded wait gave up on.
                if let Err(error) = track.queue.finish() {
                    self.fail("pad", &error);
                    return Closing::Done(self.ended_sound());
                }
                let silent_tap = !self.interrupted && track.queue.losses.permits_silence_only();
                if !track.queue.appended_source_buffer && !silent_tap {
                    self.fail("close", &SoundError::new("no PCM samples were accepted"));
                    return Closing::Done(self.ended_sound());
                }
                self.close_file()
            }
            Mode::Encoded(track) => {
                if let Err(error) = track.queue.finish() {
                    self.fail("close", &error);
                    return Closing::Done(self.ended_sound());
                }
                if !track.queue.appended_source_buffer {
                    self.fail("close", &SoundError::new("no encoded samples were accepted"));
                    return Closing::Done(self.ended_sound());
                }
                self.close_file()
            }
        }
    }

    fn close_file(&mut self) -> Closing {
        let track = match std::mem::replace(&mut self.mode, Mode::Ended(capture_failed())) {
            Mode::Pcm(track) => ClosingTrack::Pcm(track),
            Mode::Encoded(track) => ClosingTrack::Encoded(track),
            other => {
                self.mode = other;
                return Closing::Done(self.ended_sound());
            }
        };
        let file = match &track {
            ClosingTrack::Pcm(track) => &track.queue.file,
            ClosingTrack::Encoded(track) => &track.queue.file,
        };
        file.mark_finished();
        let closer = file.closer();
        self.mode = Mode::Closing(Box::new(track));
        Closing::Closing(closer)
    }

    fn ended_sound(&self) -> ScreenVideoSound {
        match &self.mode {
            Mode::Ended(sound) => sound.clone(),
            _ => capture_failed(),
        }
    }

    /// Reads what the closed file holds.
    pub fn complete_finish(&mut self, outcome: CloseOutcome, end: u64) -> ScreenVideoSound {
        if !outcome.completed {
            LOG.debug(
                "Screen audio file did not close cleanly; dropping it",
                &[
                    ("status", LogValue::public(outcome.status)),
                    ("cause", outcome.error.as_ref().map_or(LogValue::public("none"), LogValue::error)),
                ],
            );
            self.remove_file("close");
            return self.finalize(capture_failed());
        }
        let byte_count = std::fs::metadata(&self.path).map_or_else(
            |error| {
                LOG.debug("Screen audio file size unreadable", &[("cause", LogValue::error(&error))]);
                0
            },
            |metadata| metadata.len(),
        );
        let file = ScreenAudioWriter::FILE_NAME.to_owned();
        let track = match std::mem::replace(&mut self.mode, Mode::Ended(capture_failed())) {
            Mode::Closing(closing) => match *closing {
                ClosingTrack::Pcm(mut pcm) => {
                    let gaps = pcm.queue.losses.finish(end);
                    ScreenAudioTrack {
                        file,
                        start_nanoseconds: 0,
                        codec: ScreenAudioCodec::Aac,
                        sample_rate: i64::from(RATE),
                        channels: i64::from(CHANNELS),
                        byte_count,
                        duration_nanoseconds: ScreenAudioGapPlanner::nanoseconds(pcm.queue.appended_end_frame, RATE),
                        gaps,
                        gaps_truncated: pcm.queue.losses.truncated().then_some(true),
                    }
                }
                ClosingTrack::Encoded(mut encoded) => {
                    let gaps = encoded.queue.losses.finish(end);
                    ScreenAudioTrack {
                        file,
                        start_nanoseconds: encoded.start_nanoseconds,
                        codec: ScreenAudioCodec::AacEld,
                        sample_rate: i64::from(encoded.sample_rate),
                        channels: i64::from(encoded.channels),
                        byte_count,
                        duration_nanoseconds: ScreenAudioGapPlanner::nanoseconds(
                            encoded.queue.appended_end_frame,
                            encoded.sample_rate,
                        ),
                        gaps,
                        gaps_truncated: encoded.queue.losses.truncated().then_some(true),
                    }
                }
            },
            _ => return self.finalize(capture_failed()),
        };
        self.finalize(ScreenVideoSound::Recorded(track))
    }

    fn finalize(&mut self, sound: ScreenVideoSound) -> ScreenVideoSound {
        self.mode = Mode::Ended(sound.clone());
        sound
    }

    /// Drops the file, keeps the video: logs the cause and settles on `capture_failed`.
    fn fail(&mut self, stage: &'static str, error: &SoundError) {
        LOG.debug(
            "Screen audio failed; the sound is dropped and the video goes on",
            &[("stage", LogValue::public(stage)), ("cause", LogValue::error(error))],
        );
        self.cancel_file();
        self.remove_file("fail");
        self.mode = Mode::Ended(capture_failed());
    }

    fn cancel_file(&self) {
        match &self.mode {
            Mode::Pcm(track) => track.queue.file.cancel(),
            Mode::Encoded(track) => track.queue.file.cancel(),
            Mode::Idle | Mode::Closing(_) | Mode::Ended(_) => {}
        }
    }

    /// Deletes the file; a missing file is expected, any other failure goes to the debug log.
    fn remove_file(&self, stage: &'static str) {
        if let Err(error) = std::fs::remove_file(&self.path)
            && error.kind() != ErrorKind::NotFound
        {
            LOG.debug(
                "Screen audio file could not be removed",
                &[("stage", LogValue::public(stage)), ("cause", LogValue::error(&error))],
            );
        }
    }
}

fn capture_failed() -> ScreenVideoSound {
    ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed)
}
