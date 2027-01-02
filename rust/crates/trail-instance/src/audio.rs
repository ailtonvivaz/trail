//! Each live output and recording has its own authenticated app stream. Neither
//! uses a host audio tap or microphone.
mod live;
pub(crate) use live::play;
mod mixer;

use async_trait::async_trait;
use mixer::{Mixer, frames, nanos};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use trail_base::{OwnedTask, SharedClock, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{
    ScreenVideoSound, ScreenVideoSoundUnavailableReason as Reason, ScreenVideoStillness, ScreenVideoTimeline,
};
use trail_screen_recording::{
    ScreenAudioPcmBlock, ScreenAudioSampleFormat, ScreenVideoSoundFiles, ScreenVideoSoundTrack,
    UnavailableScreenVideoSound,
};

use super::{InstanceControl, registry::LOG};

/// One authenticated, single-use connection. Stop ends delivery after draining any pending page.
#[async_trait]
pub trait Source: Send {
    async fn record(self: Box<Self>, output: &mut dyn Output, stop: CancellationToken) -> TrailResult<()>;
}

/// One interleaved signed 16-bit little-endian packet, on the host's uptime clock.
pub struct Packet {
    pub stream: u64,
    pub host_nanoseconds: u64,
    pub sample_rate: u32,
    pub channels: u32,
    pub pcm: Vec<u8>,
}

pub trait Output: Send {
    fn host_nanoseconds(&self) -> u64;
    fn submit(&mut self, packet: Packet) -> TrailResult<()>;
}

struct Recording {
    files: Arc<dyn ScreenVideoSoundFiles>,
    writer: Arc<dyn ScreenVideoSoundTrack>,
    clock: SharedClock,
    zero: u64,
    mixer: Mixer,
}

impl Output for Recording {
    fn host_nanoseconds(&self) -> u64 {
        self.files.host_nanoseconds()
    }

    fn submit(&mut self, packet: Packet) -> TrailResult<()> {
        // Map each packet separately. The uptime and recording clocks may differ across sleep.
        let host = self.host_nanoseconds();
        let elapsed = self.clock.now().saturating_sub(self.zero);
        let offset = i128::from(elapsed) + i128::from(packet.host_nanoseconds) - i128::from(host);
        self.mixer.add(packet, offset, elapsed)?;
        self.flush(elapsed.saturating_sub(250_000_000), false);
        Ok(())
    }
}

impl Recording {
    fn flush(&mut self, until: u64, last: bool) {
        let host = self.host_nanoseconds();
        let elapsed = self.clock.now().saturating_sub(self.zero);
        self.mixer.flush(frames(until), last, |start, samples| {
            let stamp = host.saturating_sub(elapsed.saturating_sub(nanos(start)));
            self.writer.append_pcm(ScreenAudioPcmBlock {
                host_nanoseconds: stamp,
                samples: samples.into(),
                format: ScreenAudioSampleFormat::Float32,
                sample_rate: mixer::RATE,
                channels: 2,
            });
        });
    }
}

struct AppSound {
    files: Arc<dyn ScreenVideoSoundFiles>,
    source: Mutex<Option<Box<dyn Source>>>,
}

/// Authenticate before reporting that recording started. A failed audio connection must
/// leave the picture available, with an explicit reason in the capture result.
pub(super) async fn prepare(
    control: &dyn InstanceControl,
    files: Arc<dyn ScreenVideoSoundFiles>,
) -> Arc<dyn ScreenVideoSoundFiles> {
    let source = if control.supports_audio() {
        match tokio::time::timeout(Duration::from_secs(3), control.audio()).await {
            Ok(Ok(source)) => Some(source),
            Ok(Err(error)) => {
                LOG.debug("App audio could not attach", &[("error.code", LogValue::public(error.code))]);
                None
            }
            Err(_) => {
                LOG.debug("Attaching app audio timed out", &[]);
                None
            }
        }
    } else {
        None
    };
    Arc::new(AppSound { files, source: Mutex::new(source) })
}

impl ScreenVideoSoundFiles for AppSound {
    fn host_nanoseconds(&self) -> u64 {
        self.files.host_nanoseconds()
    }

    fn make(
        &self,
        directory: &Path,
        timeline: Arc<ScreenVideoTimeline>,
        clock: SharedClock,
        stillness: Arc<ScreenVideoStillness>,
    ) -> Arc<dyn ScreenVideoSoundTrack> {
        let Some(source) = self.source.lock().unwrap_or_else(PoisonError::into_inner).take() else {
            return Arc::new(UnavailableScreenVideoSound::new(Reason::CaptureFailed));
        };
        let zero = timeline.started_at_monotonic_nanoseconds();
        let writer = self.files.make(directory, timeline, clock.clone(), stillness);
        // No packets is not evidence of silence. The app may use an unsupported output API.
        writer.expect_pcm();
        let mut output =
            Recording { files: self.files.clone(), writer: writer.clone(), clock, zero, mixer: Mixer::default() };
        let stop = CancellationToken::new();
        let ending = stop.clone();
        let producer = OwnedTask::spawn(async move {
            let result = source.record(&mut output, ending).await;
            (output, result)
        });
        Arc::new(Track { writer, stop, producer: tokio::sync::Mutex::new(Some(producer)) })
    }
}

/// Ends with the file and how its source ended.
type Producer = OwnedTask<(Recording, TrailResult<()>)>;

struct Track {
    writer: Arc<dyn ScreenVideoSoundTrack>,
    stop: CancellationToken,
    producer: tokio::sync::Mutex<Option<Producer>>,
}

#[async_trait]
impl ScreenVideoSoundTrack for Track {
    async fn finish(&self, end: u64) -> ScreenVideoSound {
        let mut guard = self.producer.lock().await;
        if let Some(producer) = guard.take() {
            self.stop.cancel();
            match tokio::time::timeout(Duration::from_secs(1), producer).await {
                Ok(Some((mut output, result))) => {
                    output.flush(end, true);
                    if let Err(error) = result {
                        LOG.debug("App audio ended early", &[("error.code", LogValue::public(error.code))]);
                        self.writer.mark_interrupted();
                    }
                }
                _ => {
                    LOG.debug("App audio stopped before the last packet was available", &[]);
                    self.writer.mark_interrupted();
                }
            }
        }
        self.writer.finish(end).await
    }
}
