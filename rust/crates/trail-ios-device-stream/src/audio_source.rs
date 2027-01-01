use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tokio::runtime::Handle;
use tokio::sync::watch;
use trail_ios_device_contracts::{
    IosDeviceAudioEvent, IosDeviceAudioEventHandler, IosDeviceAudioFormat, IosDeviceAudioStream,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ScreenVideoSoundUnavailableReason;
use trail_screen_recording::{ScreenAudioEncodedUnit, ScreenVideoSoundTrack};

#[cfg(target_os = "macos")]
use crate::native::SerialQueue;
#[cfg(not(target_os = "macos"))]
use crate::portable::SerialQueue;
use crate::screen_stream_hub::IosDeviceScreenStreamHub;

static LOG: Logger = Logger::new(Area::Ios, "device-audio");

/// Zero for a value no format has; the sound file then refuses the unit and says so.
fn unsigned(value: i64) -> u32 {
    u32::try_from(value).unwrap_or(0)
}

#[derive(Default)]
struct State {
    /// Closes when the open has finished.
    open: Option<watch::Receiver<()>>,
    stream: Option<Arc<dyn IosDeviceAudioStream>>,
    format: Option<IosDeviceAudioFormat>,
    sink: Option<Arc<dyn ScreenVideoSoundTrack>>,
    failed: bool,
    stopped: bool,
    filled_units: u64,
}

/// The sound of one physical iPhone recording. CoreMediaIO already sends PCM beside the
/// pictures. On iOS 27+ DisplayService adds a sound stream to the running video's client
/// session, AAC-ELD written as it comes.
///
/// The video is never restarted for it: the mirror's stream, or the one the recording opened, stays
/// as it is and the sound joins its session. No fallback transport: when the device refuses or the
/// stream fails, the recording says the sound could not be captured (cause in the debug log) and the
/// video carries on.
///
/// The DisplayService sound session holds the iPhone microphone, so it lives only while the recording runs: `begin`
/// opens it (overlapping the video's wait for its first keyframe), `stop` stops it by name, alone,
/// leaving the video to the mirror.
///
/// Units read before `attach` are dropped (the writer starts the track where its first unit sits).
/// Units go to the writer on a serial queue of this source, never on the library's generation
/// thread, which must not block.
pub struct IosDeviceAudioSource {
    screen_stream: Arc<IosDeviceScreenStreamHub>,
    device_id: String,
    delivery: SerialQueue,
    runtime: Handle,
    state: Mutex<State>,
}

impl IosDeviceAudioSource {
    /// Must be called inside the async runtime, which runs the source's work from then on.
    pub fn for_recording(
        screen_stream: Arc<IosDeviceScreenStreamHub>,
        device_id: impl Into<String>,
        requested: bool,
    ) -> Option<Arc<Self>> {
        if !requested {
            return None;
        }
        let source = Self::new(screen_stream, device_id);
        source.begin();
        Some(source)
    }

    fn new(screen_stream: Arc<IosDeviceScreenStreamHub>, device_id: impl Into<String>) -> Arc<Self> {
        Arc::new(Self {
            screen_stream,
            device_id: device_id.into(),
            delivery: SerialQueue::new("app.vivaz.trail.ios-device-audio"),
            runtime: Handle::current(),
            state: Mutex::new(State::default()),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Opens the sound stream on the device stream the recording subscribed to.
    fn begin(self: &Arc<Self>) {
        if self.screen_stream.has_muxed_sound() {
            self.screen_stream.record_pcm(self);
            return;
        }
        let (opening, finished) = watch::channel(());
        self.lock().open = Some(finished);
        let source = self.clone();
        self.runtime.spawn(async move {
            source.open().await;
            drop(opening);
        });
    }

    async fn open(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        let events: IosDeviceAudioEventHandler = Arc::new(move |event| {
            if let Some(source) = weak.upgrade() {
                source.receive(event);
            }
        });
        let audio = match self.screen_stream.open_audio(events).await {
            Ok(audio) => audio,
            Err(failure) => {
                LOG.debug(
                    "physical device sound did not open; the recording goes on without it",
                    &[
                        ("device", LogValue::id(&self.device_id)),
                        ("error.type", LogValue::error_type(&failure)),
                        ("error", LogValue::error(&failure)),
                    ],
                );
                self.fail();
                return;
            }
        };
        let kept = {
            let mut state = self.lock();
            let kept = !state.stopped && !state.failed;
            if kept {
                state.format = Some(audio.format().clone());
                state.stream = Some(audio.clone());
            }
            kept
        };
        if !kept {
            // Stopped (or failed) while it opened: it must not outlive the recording.
            self.close(audio, "open-after-stop").await;
        }
    }

    /// Gives the source the recording's writer; a source that already failed abandons it right
    /// away.
    pub fn attach(&self, sink: Arc<dyn ScreenVideoSoundTrack>) {
        if self.screen_stream.has_muxed_sound() {
            // USB sends silence too. An empty stream means capture failed.
            sink.expect_pcm();
        }
        let failed = {
            let mut state = self.lock();
            state.sink = Some(sink.clone());
            state.failed
        };
        if failed {
            sink.abandon(ScreenVideoSoundUnavailableReason::CaptureFailed);
        }
    }

    /// Stops the sound stream on the device (by name; the video goes on). Idempotent.
    pub async fn stop(&self) {
        let open = {
            let mut state = self.lock();
            state.stopped = true;
            state.open.clone()
        };
        if self.screen_stream.has_muxed_sound() {
            // No new block can be queued past the stop flag. Drain accepted blocks before
            // the recorder closes its file or hands it to another generation.
            let (done, drained) = tokio::sync::oneshot::channel();
            self.delivery.exec_async(move || {
                if done.send(()).is_err() {
                    LOG.debug("USB audio drain no longer awaited", &[]);
                }
            });
            if drained.await.is_err() {
                LOG.debug("USB audio delivery stopped before draining", &[]);
            }
            return;
        }
        // The open's own task closes a stream that arrives after the stop.
        if let Some(mut open) = open {
            // Nothing is ever sent: the channel closes when the open ends.
            while open.changed().await.is_ok() {}
        }
        let (stream, filled) = {
            let mut state = self.lock();
            (state.stream.take(), state.filled_units)
        };
        if filled > 0 {
            LOG.debug(
                "physical device sound: lost packets were filled with silence",
                &[("device", LogValue::id(&self.device_id)), ("units", LogValue::public(filled))],
            );
        }
        if let Some(stream) = stream {
            self.close(stream, "stop").await;
        }
    }

    pub(crate) fn receive_pcm(&self, data: bytes::Bytes, host_nanoseconds: u64) {
        use trail_screen_recording::{ScreenAudioPcmBlock, ScreenAudioSampleFormat};

        let state = self.lock();
        if state.stopped || state.failed {
            return;
        }
        if let Some(sink) = state.sink.clone() {
            self.delivery.exec_async(move || {
                sink.append_pcm(ScreenAudioPcmBlock {
                    samples: data,
                    format: ScreenAudioSampleFormat::Int16,
                    sample_rate: 48_000,
                    channels: 2,
                    host_nanoseconds,
                });
            });
        }
    }

    /// Library events, on the generation thread; nothing here blocks.
    fn receive(self: &Arc<Self>, event: IosDeviceAudioEvent) {
        match event {
            IosDeviceAudioEvent::Unit { data, host_nanoseconds, filled, .. } => {
                let target = {
                    let mut state = self.lock();
                    if state.failed || state.stopped {
                        return;
                    }
                    let (Some(sink), Some(format)) = (state.sink.clone(), state.format.clone()) else { return };
                    if filled {
                        state.filled_units = state.filled_units.wrapping_add(1);
                    }
                    (sink, format)
                };
                let (sink, format) = target;
                let unit = ScreenAudioEncodedUnit {
                    payload: data,
                    audio_specific_config: format.audio_specific_config.into(),
                    sample_rate: unsigned(format.sample_rate),
                    channels: unsigned(format.channels),
                    frames_per_packet: unsigned(format.frames_per_packet),
                    host_nanoseconds,
                };
                self.delivery.exec_async(move || sink.append_encoded(unit));
            }
            IosDeviceAudioEvent::Stalled(detail) => LOG.debug(
                "physical device sound stalled; the gap is filled when it comes back",
                &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
            ),
            IosDeviceAudioEvent::Ended(detail) => {
                if self.lock().stopped {
                    return;
                }
                LOG.debug(
                    "physical device sound ended during the recording; the video goes on",
                    &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
                );
                self.fail();
                // The stream is over on the device side; release the handle off this thread.
                let source = self.clone();
                self.runtime.spawn(async move {
                    let stream = source.lock().stream.take();
                    if let Some(stream) = stream {
                        source.close(stream, "ended").await;
                    }
                });
            }
            IosDeviceAudioEvent::Issue(detail) => LOG.debug(
                "physical device sound: best-effort step failed",
                &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
            ),
        }
    }

    /// Marks the source failed and interrupts the writer: sound already written is kept, none
    /// written is a capture failure (a no-op once it finished).
    fn fail(&self) {
        let sink = {
            let mut state = self.lock();
            if state.failed {
                return;
            }
            state.failed = true;
            state.sink.clone()
        };
        // After the units already queued, so the writer does not reopen on a late one.
        if let Some(sink) = sink {
            self.delivery.exec_async(move || sink.mark_interrupted());
        }
    }

    async fn close(&self, stream: Arc<dyn IosDeviceAudioStream>, stage: &'static str) {
        if let Err(failure) = stream.close().await {
            // Not confirmed: the sound stream belongs to the video's client session, so it ends
            // with it at the latest (and the orphan marker covers a daemon that dies first).
            LOG.debug(
                "physical device sound stop was not confirmed; it ends with the screen stream",
                &[
                    ("device", LogValue::id(&self.device_id)),
                    ("stage", LogValue::public(stage)),
                    ("error.type", LogValue::error_type(&failure)),
                    ("error", LogValue::error(&failure)),
                ],
            );
        }
    }
}
