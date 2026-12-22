//! Plays audio into Trail Microphone's feed, an output-only device: the driver returns what it
//! gets on the Trail Microphone input, which is what a simulator routed to it records. The feed
//! has no input, so playing never counts as using a microphone; any input stream a device has is
//! still turned off for this IO.
//!
//! The audio is either prepared (a file or speech, from its start at each recording) or the Mac's
//! microphone, opened at each start and closed at each stop, so the Mac's input is open only while
//! the app records.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_tools::{
    HostMicrophone, HostMicrophoneRecording, MicrophoneEventSink, MicrophoneLevelMeter, MicrophoneProviderEvent,
};

use crate::native::{self, OutputBuffers, PlaybackProc};
use crate::{LOG, LiveAudioRing, MicrophoneAudio};

/// Resolves the device played into, on every start: Core Audio assigns a new ID when it restarts.
pub type PlaybackDevice = Arc<dyn Fn() -> Option<u32> + Send + Sync>;

/// What plays into Trail Microphone while the app records.
pub trait MicrophonePlayback: Send + Sync {
    /// Starts from the beginning of the audio.
    fn start(&self) -> TrailResult<()>;
    /// Stops sending audio. Safe to call more than once.
    fn stop(&self);
    /// Seconds of audio delivered so far.
    fn duration(&self) -> f64;
}

struct Host {
    microphone: Arc<dyn HostMicrophone>,
    input: Option<String>,
    on_event: MicrophoneEventSink,
}

/// What the real-time thread reads and counts.
struct Rendering {
    /// Mono samples at the driver's rate.
    samples: Vec<f32>,
    looping: bool,
    host: bool,
    live: LiveAudioRing,
    frames: AtomicUsize,
}

impl Rendering {
    /// Runs on Core Audio's real-time thread: no locks and no allocation.
    fn render(&self, output: &mut OutputBuffers<'_>) {
        if self.host {
            self.render_live(output);
        } else {
            self.render_prepared(output);
        }
    }

    fn render_live(&self, output: &mut OutputBuffers<'_>) {
        let mut written = 0;
        for index in 0..output.len() {
            let Some((frames, channels)) = output.shape(index) else { continue };
            // One read per callback: every buffer gets the same frames.
            if index == 0 {
                if let Some(samples) = output.samples(index) {
                    self.live.take(samples, frames, channels);
                }
            } else if let Some((first_frames, first_channels)) = output.shape(0) {
                for frame in 0..frames {
                    let value = if frame < first_frames { output.sample(0, frame * first_channels) } else { Some(0.0) };
                    let Some(value) = value else { break };
                    if let Some(samples) = output.samples(index) {
                        samples[frame * channels..(frame + 1) * channels].fill(value);
                    }
                }
            }
            written = written.max(frames);
        }
        self.frames.store(self.frames.load(Ordering::Relaxed) + written, Ordering::Relaxed);
    }

    fn render_prepared(&self, output: &mut OutputBuffers<'_>) {
        let position = self.frames.load(Ordering::Relaxed);
        let mut written = 0;
        for index in 0..output.len() {
            let Some((frames, channels)) = output.shape(index) else { continue };
            let Some(samples) = output.samples(index) else { continue };
            for (frame, out) in samples.chunks_exact_mut(channels).take(frames).enumerate() {
                let mut at = position + frame;
                if self.looping && !self.samples.is_empty() {
                    at %= self.samples.len();
                }
                out.fill(self.samples.get(at).copied().unwrap_or(0.0));
            }
            written = written.max(frames);
        }
        self.frames.store(position + written, Ordering::Relaxed);
    }
}

pub struct TrailMicrophonePlayback {
    device: PlaybackDevice,
    rendering: Arc<Rendering>,
    /// The Mac's microphone and who hears about it; none for prepared audio.
    host: Option<Host>,
    running: Mutex<Option<PlaybackProc>>,
    capture: Mutex<Option<Box<dyn HostMicrophoneRecording>>>,
}

impl TrailMicrophonePlayback {
    /// `pcm` is headerless mono signed 16-bit at 48 kHz, as [`MicrophoneAudio`] prepares it.
    pub fn prepared(device: PlaybackDevice, pcm: &[u8], looping: bool) -> Self {
        let samples =
            pcm.chunks_exact(2).map(|bytes| f32::from(i16::from_le_bytes([bytes[0], bytes[1]])) / 32_768.0).collect();
        Self::new(device, samples, looping, None)
    }

    /// Plays the Mac's microphone live. `input` is the Mac's input to play; none follows its
    /// default input. `on_event` gets its level, and `Failed` if the capture stops on its own.
    pub fn live(
        device: PlaybackDevice,
        microphone: Arc<dyn HostMicrophone>,
        input: Option<String>,
        on_event: MicrophoneEventSink,
    ) -> Self {
        Self::new(device, Vec::new(), false, Some(Host { microphone, input, on_event }))
    }

    fn new(device: PlaybackDevice, samples: Vec<f32>, looping: bool, host: Option<Host>) -> Self {
        let rendering = Arc::new(Rendering {
            samples,
            looping,
            host: host.is_some(),
            live: LiveAudioRing::new(),
            frames: AtomicUsize::new(0),
        });
        Self { device, rendering, host, running: Mutex::default(), capture: Mutex::default() }
    }

    fn open_host(&self) -> TrailResult<()> {
        let Some(host) = &self.host else { return Ok(()) };
        self.rendering.live.reset();
        let level = host.on_event.clone();
        let meter = MicrophoneLevelMeter::new(Arc::new(move |value| level(MicrophoneProviderEvent::Level(value))));
        let failed = host.on_event.clone();
        let rendering = self.rendering.clone();
        let recording = host.microphone.capture(
            host.input.as_deref(),
            Arc::new(move || failed(MicrophoneProviderEvent::Failed)),
            Arc::new(move |pcm| {
                rendering.live.write(pcm);
                meter.feed(pcm);
            }),
        )?;
        *self.capture.lock().unwrap_or_else(PoisonError::into_inner) = Some(recording);
        Ok(())
    }

    fn close_host(&self) {
        let mut capture = self.capture.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(recording) = capture.take() {
            recording.stop();
        }
    }

    fn failure(status: i32) -> TrailError {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "Trail Microphone could not play the audio. Check it with trail microphone driver.",
        )
        .retryable(true)
        .detail("status", status.to_string())
    }
}

impl MicrophonePlayback for TrailMicrophonePlayback {
    fn start(&self) -> TrailResult<()> {
        let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
        if running.is_some() {
            return Ok(());
        }
        let device = (self.device)().ok_or_else(|| Self::failure(native::BAD_DEVICE_STATUS))?;
        self.rendering.frames.store(0, Ordering::Relaxed);
        // Open the Mac's input first: what it captures from here on is the recording's.
        self.open_host()?;
        let rendering = self.rendering.clone();
        match PlaybackProc::start(device, move |output| rendering.render(output)) {
            Ok(started) => {
                *running = Some(started);
                Ok(())
            }
            Err(status) => {
                self.close_host();
                Err(Self::failure(status))
            }
        }
    }

    fn stop(&self) {
        {
            let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(proc) = running.take() {
                let (stopped, destroyed) = proc.stop();
                if stopped != 0 || destroyed != 0 {
                    LOG.debug(
                        "Could not stop Trail Microphone playback",
                        &[("stop", LogValue::public(stopped)), ("destroy", LogValue::public(destroyed))],
                    );
                }
            }
        }
        self.close_host();
    }

    fn duration(&self) -> f64 {
        let played = self.rendering.frames.load(Ordering::Relaxed);
        let samples = self.rendering.samples.len();
        let delivered =
            if self.rendering.looping || self.host.is_some() || samples == 0 { played } else { played.min(samples) };
        delivered as f64 / f64::from(MicrophoneAudio::SAMPLE_RATE)
    }
}

impl Drop for TrailMicrophonePlayback {
    fn drop(&mut self) {
        self.stop();
    }
}
