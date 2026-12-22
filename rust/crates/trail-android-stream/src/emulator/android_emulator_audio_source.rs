//! The sound of one Emulator recording: the Emulator's own gRPC `streamAudio` (48 kHz stereo signed
//! 16-bit PCM, `MODE_REAL_TIME`), over the Session's single Emulator connection. It carries the
//! device volume, so the file holds what the person hears, and the guest keeps playing. No second
//! server and no Android version limit (measured: 685 packets for 8.01 s of audio in 8.01 s of
//! clock, continuous stamps).
//!
//! Timestamps: `AudioPacket.timestamp` is microseconds on the Emulator's clock. The first packet is
//! anchored to the host clock once and later packets are placed by the stamp's distance from the
//! first (`ScreenAudioDeviceClockAnchor`, the scheme the scrcpy source uses), after
//! `AndroidEmulatorAudioStamps` takes their jitter out.
//!
//! Lifecycle: `begin` opens the stream at once so it overlaps the video's wait for its first
//! keyframe; packets that arrive before `attach` are dropped. The Emulator can stay quiet until the
//! guest starts playing, so the source stays open until the video ends. `stop` ends the stream and
//! is idempotent; the recorder calls it when it detaches.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_android::log::STREAM;
use trail_android_control::AndroidEmulatorAudioPacket;
use trail_base::{OwnedTask, ThrowingEventStream, TrailError, TrailResult};
use trail_logging::LogValue;
use trail_screen_recording::{ScreenAudioPcmBlock, ScreenAudioSampleFormat, ScreenVideoSoundTrack};

use crate::shared::ScreenAudioDeviceClockAnchor;

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: u32 = 2;
const BYTES_PER_FRAME: usize = 4;

pub type AndroidEmulatorAudioPackets =
    Arc<dyn Fn() -> TrailResult<ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError>> + Send + Sync>;
pub type HostTime = Arc<dyn Fn() -> u64 + Send + Sync>;

#[derive(Default)]
struct State {
    task: Option<OwnedTask<()>>,
    sink: Option<Arc<dyn ScreenVideoSoundTrack>>,
    failed: bool,
    stopped: bool,
}

struct Inner {
    serial: String,
    packets: AndroidEmulatorAudioPackets,
    host_now: HostTime,
    state: Mutex<State>,
}

pub struct AndroidEmulatorAudioSource {
    inner: Arc<Inner>,
}

impl AndroidEmulatorAudioSource {
    pub fn new(serial: impl Into<String>, host_now: HostTime, packets: AndroidEmulatorAudioPackets) -> Self {
        let inner = Inner { serial: serial.into(), packets, host_now, state: Mutex::default() };
        Self { inner: Arc::new(inner) }
    }

    /// Opens the stream in the background. Idempotent.
    pub fn begin(&self) {
        let mut state = self.inner.lock();
        if state.task.is_some() || state.stopped {
            return;
        }
        let inner = self.inner.clone();
        state.task = Some(OwnedTask::spawn(async move { inner.run().await }));
    }

    /// Hands over the recording's sound file. A source that already failed or stopped abandons it at
    /// once.
    pub fn attach(&self, sink: Arc<dyn ScreenVideoSoundTrack>) {
        sink.expect_pcm();
        let already_failed = {
            let mut state = self.inner.lock();
            state.sink = Some(sink.clone());
            state.failed || state.stopped
        };
        if already_failed {
            sink.mark_interrupted();
        }
    }

    /// Ends the stream (dropping it cancels the gRPC call) and waits for the read to finish.
    pub async fn stop(&self) {
        let task = {
            let mut state = self.inner.lock();
            state.stopped = true;
            state.task.take()
        };
        if let Some(task) = task {
            task.cancel();
            // Cancelled or finished, both end the read.
            let _ = task.value().await;
        }
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn run(&self) {
        let mut packets = match (self.packets)() {
            Ok(packets) => packets,
            Err(error) => return self.fail(Some(&error)),
        };
        let mut anchor = ScreenAudioDeviceClockAnchor::default();
        let mut stamps = AndroidEmulatorAudioStamps::default();
        loop {
            let packet = match packets.next().await {
                Ok(Some(packet)) => packet,
                Ok(None) => break,
                Err(error) => return self.fail(Some(&error)),
            };
            let arrived = (self.host_now)();
            let usable = packet.pcm.len() - packet.pcm.len() % BYTES_PER_FRAME;
            if usable == 0 {
                continue;
            }
            let frames = (usable / BYTES_PER_FRAME) as u64;
            let block_nanoseconds = frames * 1_000_000_000 / u64::from(SAMPLE_RATE);
            let stamp = stamps.steady(packet.timestamp_microseconds, frames);
            let host = anchor.host_nanoseconds(stamp, arrived, block_nanoseconds);
            let sink = {
                let state = self.lock();
                if state.failed || state.stopped { None } else { state.sink.clone() }
            };
            if let Some(sink) = sink {
                sink.append_pcm(ScreenAudioPcmBlock {
                    samples: packet.pcm.slice(..usable),
                    format: ScreenAudioSampleFormat::Int16,
                    sample_rate: SAMPLE_RATE,
                    channels: CHANNELS,
                    host_nanoseconds: host,
                });
            }
        }
        // The Emulator ended the stream; a normal stop cancels the task before it gets here.
        self.fail(None);
    }

    /// Setup or mid-recording failure: the video carries on. Sound already written is kept (the file
    /// ends at the last sample); with none written the sound reports `capture_failed`.
    fn fail(&self, error: Option<&TrailError>) {
        let sink = {
            let mut state = self.lock();
            if state.failed || state.stopped {
                return;
            }
            state.failed = true;
            state.sink.clone()
        };
        match error {
            Some(error) => STREAM.error(
                "android_emulator_audio_failed",
                &[("serial", LogValue::private(&self.serial)), ("error", LogValue::private(error))],
            ),
            None => STREAM.error(
                "android_emulator_audio_failed",
                &[("serial", LogValue::private(&self.serial)), ("reason", LogValue::public("stream_ended"))],
            ),
        }
        if let Some(sink) = sink {
            sink.mark_interrupted();
        }
    }
}

/// The Emulator stamps a packet when it hands it over, so stamps of continuous sound swing by about
/// 12 ms either way (measured over 14 recordings). Taken as they come, each late one opens a few
/// milliseconds of silence in the middle of a word. A packet that is late by no more than the
/// tolerance continues the sound before it; a later one follows a real pause and keeps its own stamp.
#[derive(Default)]
struct AndroidEmulatorAudioStamps {
    /// The stamp the current stretch of continuous sound starts at, and its frames so far.
    stretch: Option<(u64, u64)>,
}

impl AndroidEmulatorAudioStamps {
    const TOLERANCE_MICROSECONDS: u64 = 30_000;

    fn steady(&mut self, stamp: u64, frames: u64) -> u64 {
        if let Some((start, so_far)) = self.stretch {
            let expected = start + so_far * 1_000_000 / u64::from(SAMPLE_RATE);
            if stamp <= expected + Self::TOLERANCE_MICROSECONDS {
                self.stretch = Some((start, so_far + frames));
                return expected;
            }
        }
        self.stretch = Some((stamp, frames));
        stamp
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packets_that_swing_around_their_time_continue_the_sound_and_only_a_real_pause_moves_it() {
        let mut stamps = AndroidEmulatorAudioStamps::default();
        // 10 ms packets handed over up to 12 ms late or early, then 100 ms of nothing.
        let handed_over = [1_000_000, 1_022_000, 1_013_000, 1_042_000, 1_028_000, 1_150_000, 1_172_000];
        assert_eq!(
            handed_over.map(|stamp| stamps.steady(stamp, 480)),
            [1_000_000, 1_010_000, 1_020_000, 1_030_000, 1_040_000, 1_150_000, 1_160_000]
        );
    }
}
