//! The sound file of a recording, behind a trait: writing one takes an AAC encoder, which the
//! platform provides. Without one the video is recorded without sound and says why.

use async_trait::async_trait;
use trail_runtime::{ScreenVideoSound, ScreenVideoSoundUnavailableReason};

#[async_trait]
pub trait ScreenVideoSoundTrack: Send + Sync {
    /// The recording lost its Session and may go on with another source: until `resume`, what the
    /// source being let go reports says nothing about the video's sound.
    fn suspend(&self) {}

    /// A new source feeds the file from here on.
    fn resume(&self) {}

    /// Closes the file at the video's end, in nanoseconds on the video's clock, and says what
    /// became of the sound.
    async fn finish(&self, end_offset_nanoseconds: u64) -> ScreenVideoSound;
}

/// Sound that was asked for and cannot be recorded.
pub struct UnavailableScreenVideoSound(pub ScreenVideoSoundUnavailableReason);

#[async_trait]
impl ScreenVideoSoundTrack for UnavailableScreenVideoSound {
    async fn finish(&self, _end_offset_nanoseconds: u64) -> ScreenVideoSound {
        ScreenVideoSound::Unavailable(self.0)
    }
}
