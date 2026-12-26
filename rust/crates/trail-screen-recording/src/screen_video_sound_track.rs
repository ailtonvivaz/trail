//! The sound file of a recording, behind traits: writing one takes an AAC encoder, which the
//! platform provides. Without one the video is recorded without sound and says why.

use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use bytes::Bytes;
use trail_base::SharedClock;
use trail_runtime::{ScreenVideoSound, ScreenVideoSoundUnavailableReason, ScreenVideoStillness, ScreenVideoTimeline};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScreenAudioSampleFormat {
    Float32,
    Int16,
}

impl ScreenAudioSampleFormat {
    pub fn bytes_per_sample(self) -> usize {
        match self {
            Self::Float32 => 4,
            Self::Int16 => 2,
        }
    }
}

/// One block of interleaved linear PCM.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenAudioPcmBlock {
    pub samples: Bytes,
    pub format: ScreenAudioSampleFormat,
    pub sample_rate: u32,
    pub channels: u32,
    /// Host time of the block's first sample ([`ScreenVideoSoundFiles::host_nanoseconds`]).
    pub host_nanoseconds: u64,
}

/// One AAC-ELD access unit from a source that already encodes (the iPhone), written without
/// decoding.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenAudioEncodedUnit {
    pub payload: Bytes,
    /// The stream's AudioSpecificConfig.
    pub audio_specific_config: Bytes,
    pub sample_rate: u32,
    pub channels: u32,
    pub frames_per_packet: u32,
    /// Host time of the unit's first sample.
    pub host_nanoseconds: u64,
}

impl ScreenAudioEncodedUnit {
    /// A unit of the usual stream: 48 kHz stereo, 480 frames a packet.
    pub fn new(payload: Bytes, audio_specific_config: Bytes, host_nanoseconds: u64) -> Self {
        Self {
            payload,
            audio_specific_config,
            sample_rate: 48_000,
            channels: 2,
            frames_per_packet: 480,
            host_nanoseconds,
        }
    }
}

/// The sound file of one recording. A source feeds one kind of sound only.
#[async_trait]
pub trait ScreenVideoSoundTrack: Send + Sync {
    /// A source that sends PCM even for silence feeds the file from here on.
    fn expect_pcm(&self) {}

    /// Gaps between blocks are silence.
    fn append_pcm(&self, _block: ScreenAudioPcmBlock) {}

    fn append_encoded(&self, _unit: ScreenAudioEncodedUnit) {}

    /// The source cannot deliver: the video has no sound, for this reason.
    fn abandon(&self, _reason: ScreenVideoSoundUnavailableReason) {}

    /// The source ended early: what was written is kept.
    fn mark_interrupted(&self) {}

    /// The recording lost its Session and may go on with another source: until `resume`, what the
    /// source being let go reports says nothing about the video's sound.
    fn suspend(&self) {}

    /// A new source feeds the file from here on.
    fn resume(&self) {}

    /// Closes the file at the video's end, in nanoseconds on the video's clock, and says what
    /// became of the sound.
    async fn finish(&self, end_offset_nanoseconds: u64) -> ScreenVideoSound;
}

/// Makes the sound file of a new recording.
pub trait ScreenVideoSoundFiles: Send + Sync {
    /// `false` when no recording can have sound here: a source is then not worth starting.
    fn records_sound(&self) -> bool {
        true
    }

    /// The host clock sound is stamped with.
    fn host_nanoseconds(&self) -> u64;

    /// `stillness` is told how loud each block of sound is, on the video's clock.
    fn make(
        &self,
        directory: &Path,
        timeline: Arc<ScreenVideoTimeline>,
        clock: SharedClock,
        stillness: Arc<ScreenVideoStillness>,
    ) -> Arc<dyn ScreenVideoSoundTrack>;
}

/// Sound that was asked for and cannot be recorded.
pub struct UnavailableScreenVideoSound(Mutex<ScreenVideoSoundUnavailableReason>);

impl UnavailableScreenVideoSound {
    pub fn new(reason: ScreenVideoSoundUnavailableReason) -> Self {
        Self(Mutex::new(reason))
    }
}

#[async_trait]
impl ScreenVideoSoundTrack for UnavailableScreenVideoSound {
    fn abandon(&self, reason: ScreenVideoSoundUnavailableReason) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = reason;
    }

    async fn finish(&self, _end_offset_nanoseconds: u64) -> ScreenVideoSound {
        ScreenVideoSound::Unavailable(*self.0.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

/// A host without an encoder: every recording says its sound could not be captured.
#[derive(Debug, Clone, Copy, Default)]
pub struct UnavailableScreenVideoSoundFiles;

impl ScreenVideoSoundFiles for UnavailableScreenVideoSoundFiles {
    fn records_sound(&self) -> bool {
        false
    }

    fn host_nanoseconds(&self) -> u64 {
        0
    }

    fn make(
        &self,
        _directory: &Path,
        _timeline: Arc<ScreenVideoTimeline>,
        _clock: SharedClock,
        _stillness: Arc<ScreenVideoStillness>,
    ) -> Arc<dyn ScreenVideoSoundTrack> {
        Arc::new(UnavailableScreenVideoSound::new(ScreenVideoSoundUnavailableReason::CaptureFailed))
    }
}
