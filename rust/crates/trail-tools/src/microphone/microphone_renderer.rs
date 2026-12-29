//! What turns a file or a text into the audio a simulated microphone plays.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::MicrophoneSelection;

/// Renders a file or speech selection to headerless mono signed 16-bit PCM at 48 kHz.
#[async_trait]
pub trait MicrophoneRenderer: Send + Sync {
    /// True when this computer has no voices, so the device's own speaks and `spoken` prepares it.
    fn device_speaks(&self) -> bool {
        false
    }

    /// `wav`, a file's bytes the device's voice spoke, as `render` answers.
    async fn spoken(&self, _wav: Vec<u8>) -> TrailResult<Vec<u8>> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The device's voice is not used on this computer."))
    }

    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>>;
}
