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

use bytes::Bytes;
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
        let mut stretch = FrameStretch::default();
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
            let samples = packet.pcm.slice(..usable);
            // Measured over a minute on Linux, the Emulator's sound runs 0.1% short of its own
            // stamps, which would open a silence of the tolerance every half minute.
            let samples = if cfg!(target_os = "macos") {
                samples
            } else {
                let frames = (usable / BYTES_PER_FRAME) as u64;
                stretch.apply(samples, stamps.drift(packet.timestamp_microseconds, frames))
            };
            let frames = (samples.len() / BYTES_PER_FRAME) as u64;
            let block_nanoseconds = frames * 1_000_000_000 / u64::from(SAMPLE_RATE);
            let stamp = stamps.steady(packet.timestamp_microseconds, frames);
            let host = anchor.host_nanoseconds(stamp, arrived, block_nanoseconds);
            let sink = {
                let state = self.lock();
                if state.failed || state.stopped { None } else { state.sink.clone() }
            };
            if let Some(sink) = sink {
                sink.append_pcm(ScreenAudioPcmBlock {
                    samples,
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

    /// More than the swing of one packet, less than the tolerance.
    const DRIFT_MICROSECONDS: u64 = 15_000;

    /// The frame that a packet of `frames` gains or gives up to come back to its stamp: one is not
    /// heard, and is more than the clocks move apart in a packet.
    fn drift(&self, stamp: u64, frames: u64) -> i64 {
        let Some((start, so_far)) = self.stretch else { return 0 };
        let expected = start + so_far * 1_000_000 / u64::from(SAMPLE_RATE);
        if stamp > expected + Self::TOLERANCE_MICROSECONDS || frames < 2 {
            0
        } else if stamp > expected + Self::DRIFT_MICROSECONDS {
            1
        } else if stamp + Self::DRIFT_MICROSECONDS < expected {
            -1
        } else {
            0
        }
    }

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

/// Plays a packet in one frame more or less than it has, each frame between the two nearest ones.
#[derive(Default)]
struct FrameStretch {
    /// The last frame before the packet.
    last: [i16; CHANNELS as usize],
}

impl FrameStretch {
    fn apply(&mut self, packet: Bytes, extra: i64) -> Bytes {
        let frame = |bytes: &[u8]| [i16::from_le_bytes([bytes[0], bytes[1]]), i16::from_le_bytes([bytes[2], bytes[3]])];
        let last = self.last;
        self.last = frame(&packet[packet.len() - BYTES_PER_FRAME..]);
        if extra == 0 {
            return packet;
        }
        let frames: Vec<_> = std::iter::once(last).chain(packet.chunks_exact(BYTES_PER_FRAME).map(frame)).collect();
        let length = frames.len() - 1;
        let stretched = length.saturating_add_signed(extra as isize);
        let mut result = Vec::with_capacity(stretched * BYTES_PER_FRAME);
        // The last frame stays the last one, so packets still meet.
        for index in 1..=stretched {
            let (whole, part) = (index * length / stretched, index * length % stretched);
            for (here, next) in frames[whole].into_iter().zip(frames[(whole + 1).min(length)]) {
                let (here, next) = (i64::from(here), i64::from(next));
                let value = here + (next - here) * part as i64 / stretched as i64;
                result.extend_from_slice(&(value as i16).to_le_bytes());
            }
        }
        result.into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sound_that_runs_short_of_its_stamps_is_stretched_and_never_opens_a_silence() {
        let mut stamps = AndroidEmulatorAudioStamps::default();
        let (mut frames, mut previous_end) = (0, 1_000_000);
        // Ten minutes of 10 ms packets, each stamped 0.012 ms further than its sound reaches.
        for index in 0..60_000 {
            let stamp = 1_000_000 + index * 10_012;
            let length = 480_u64.saturating_add_signed(stamps.drift(stamp, 480));
            assert!(stamps.steady(stamp, length).abs_diff(previous_end) <= 1);
            frames += length;
            previous_end = 1_000_000 + frames * 1_000_000 / u64::from(SAMPLE_RATE);
        }
        assert!(previous_end.abs_diff(1_000_000 + 60_000 * 10_012) < 30_000);
    }

    #[test]
    fn a_stretched_packet_keeps_its_line_and_meets_the_next_one() {
        let packet = |values: std::ops::RangeInclusive<i16>| -> Bytes {
            values.flat_map(|value| [value * 100, value * -100]).flat_map(i16::to_le_bytes).collect::<Vec<_>>().into()
        };
        let left = |bytes: &Bytes| -> Vec<i16> {
            bytes.chunks_exact(4).map(|frame| i16::from_le_bytes([frame[0], frame[1]])).collect()
        };
        let mut stretch = FrameStretch::default();
        assert_eq!(stretch.apply(packet(1..=4), 0), packet(1..=4));
        assert_eq!(left(&stretch.apply(packet(5..=8), 1)), [480, 560, 640, 720, 800]);
        assert_eq!(left(&stretch.apply(packet(9..=12), -1)), [933, 1066, 1200]);
    }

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
