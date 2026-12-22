//! The virtual microphone of an Android Session's Runner.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::DeviceSessionConnection;

/// Ten minutes of mono signed 16-bit PCM at 48 kHz.
pub const MAXIMUM_MICROPHONE_AUDIO_BYTES: usize = 48_000 * 2 * 600;
/// Raw bytes of one audio chunk; in base64 it stays under the control frame limit.
pub const MAXIMUM_MICROPHONE_CHUNK_BYTES: usize = 524_288;

/// What the Runner did with a microphone set or clear.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerMicrophoneResult {
    /// True while the app's recordings read what the Runner plays.
    pub active: bool,
    /// `app_not_found` or `routing_refused` when not active after a set.
    pub reason: Option<String>,
}

impl AndroidRunnerMicrophoneResult {
    pub fn new(active: bool, reason: Option<String>) -> Self {
        Self { active, reason }
    }
}

/// The app's microphone as the Runner sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerMicrophoneState {
    pub active: bool,
    /// True while anything on the device records.
    pub recording: bool,
    /// Recordings started on the device since the last set, so a start and stop between two reads
    /// is not lost.
    pub recordings: i64,
}

/// The Runner operations the microphone is made of.
#[async_trait]
pub trait AndroidRunnerMicrophone: Send + Sync {
    async fn set_microphone(
        &self,
        package_name: &str,
        audio_bytes: usize,
        repeats: bool,
    ) -> TrailResult<AndroidRunnerMicrophoneResult>;
    async fn set_live_microphone(&self, package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult>;
    async fn append_microphone_audio(&self, offset: usize, chunk: &[u8]) -> TrailResult<bool>;
    async fn stream_microphone_audio(&self, chunk: &[u8]) -> TrailResult<bool>;
    async fn clear_microphone(&self) -> TrailResult<AndroidRunnerMicrophoneResult>;
    async fn microphone_state(&self) -> TrailResult<AndroidRunnerMicrophoneState>;
    /// The Runner's "microphone changed" pushes.
    async fn microphone_changes(&self) -> TrailResult<EventStream<()>>;
}

/// One Runner generation's virtual microphone. It ends with that Runner (a reboot, or a lock that
/// replaces it): its calls fail, its changes end, and the Runner has already unregistered its
/// audio policy, so the device records its own input again.
#[async_trait]
pub trait AndroidMicrophoneChannel: Send + Sync {
    /// Makes the Runner `package_name`'s microphone and sends `pcm` (headerless mono signed 16-bit
    /// PCM at 48 kHz; empty for silence).
    async fn set(&self, package_name: &str, pcm: &[u8], repeats: bool)
    -> TrailResult<AndroidRunnerMicrophoneResult>;
    /// Makes the Runner play what `stream` brings, as it arrives.
    async fn set_live(&self, package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult>;
    /// Live audio (headerless mono signed 16-bit PCM at 48 kHz) for a live set; false without one.
    async fn stream(&self, chunk: &[u8]) -> TrailResult<bool>;
    async fn clear(&self) -> TrailResult<AndroidRunnerMicrophoneResult>;
    async fn state(&self) -> TrailResult<AndroidRunnerMicrophoneState>;
    /// A signal each time a recording starts or stops on the device; it ends with this Runner
    /// generation.
    async fn changes(&self) -> TrailResult<EventStream<()>>;
}

/// What the microphone provider needs from an Android Session: the ready Runner's microphone.
#[async_trait]
pub trait AndroidMicrophoneConnection: DeviceSessionConnection {
    async fn microphone_channel(&self) -> TrailResult<Arc<dyn AndroidMicrophoneChannel>>;
}

/// [`AndroidMicrophoneChannel`] over the Runner.
pub struct AndroidRunnerMicrophoneChannel {
    runner: Arc<dyn AndroidRunnerMicrophone>,
}

impl AndroidRunnerMicrophoneChannel {
    pub fn new(runner: Arc<dyn AndroidRunnerMicrophone>) -> Self {
        Self { runner }
    }
}

#[async_trait]
impl AndroidMicrophoneChannel for AndroidRunnerMicrophoneChannel {
    async fn set(
        &self,
        package_name: &str,
        pcm: &[u8],
        repeats: bool,
    ) -> TrailResult<AndroidRunnerMicrophoneResult> {
        if !pcm.len().is_multiple_of(2) || pcm.len() > MAXIMUM_MICROPHONE_AUDIO_BYTES {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Choose audio up to 10 minutes long."));
        }
        let result = self.runner.set_microphone(package_name, pcm.len(), repeats).await?;
        if !result.active {
            return Ok(result);
        }
        for (index, chunk) in pcm.chunks(MAXIMUM_MICROPHONE_CHUNK_BYTES).enumerate() {
            if !self.runner.append_microphone_audio(index * MAXIMUM_MICROPHONE_CHUNK_BYTES, chunk).await? {
                return Err(TrailError::new(
                    TrailErrorCode::ProtocolMismatch,
                    "The Android Runner did not accept the microphone audio.",
                )
                .retryable(true));
            }
        }
        Ok(result)
    }

    async fn set_live(&self, package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult> {
        self.runner.set_live_microphone(package_name).await
    }

    async fn stream(&self, chunk: &[u8]) -> TrailResult<bool> {
        self.runner.stream_microphone_audio(chunk).await
    }

    async fn clear(&self) -> TrailResult<AndroidRunnerMicrophoneResult> {
        self.runner.clear_microphone().await
    }

    async fn state(&self) -> TrailResult<AndroidRunnerMicrophoneState> {
        self.runner.microphone_state().await
    }

    async fn changes(&self) -> TrailResult<EventStream<()>> {
        self.runner.microphone_changes().await
    }
}
