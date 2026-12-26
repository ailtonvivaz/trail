//! The other panel of a multi-panel device while it draws. A fold lights one panel as the other
//! goes dark, and for about a second both draw (iPhone Duo, Xcode 27.2: closed to open, the cover
//! draws until +2.0 s and the inner panel from +0.8 s); Device Hub shows both. The lit panel's
//! sequence only switches once the guest settles, so this track streams the other one meanwhile:
//! its own encoder and H.264 sequence, in the panel's native buffer layout (no turn: the client
//! maps a native buffer onto its panel directly), offered best effort as
//! [`ScreenStreamEvent::Companion`].

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use dispatch2::DispatchTime;
use trail_base::{SharedClock, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{ScreenGeometry, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamFormat,
    ScreenStreamProducerMetricsRecorder,
};

use super::framebuffer::{CallbackQueue, IosSimulatorFramebuffer};
use super::h264_encoder::{IosSimulatorH264EncodedFrame, IosSimulatorH264Encoding, IosSimulatorH264EncodingOutcome};
use super::mailbox::BoundedScreenStreamMailbox;
use super::stream_hub::IosSimulatorH264EncoderFactory;

/// The subscribers the track offers its chunks to.
pub type CompanionSubscribers = Box<dyn Fn() -> Vec<Arc<BoundedScreenStreamMailbox>> + Send + Sync>;

#[derive(Default)]
struct State {
    encoder: Option<Arc<dyn IosSimulatorH264Encoding>>,
    encoder_generation: u64,
    width: usize,
    height: usize,
    epoch_raw_value: u64,
    chunk_sequence: u64,
    frame_sequence: u64,
    in_flight: bool,
    pending: Option<IosSimulatorFramebuffer>,
    latest: Option<IosSimulatorFramebuffer>,
    force_keyframe: bool,
    idle_deadline: Option<u64>,
}

/// Media-queue confined: every method runs on the hub's media queue.
pub struct IosSimulatorCompanionTrack {
    media_queue: CallbackQueue,
    encoder_factory: Arc<dyn IosSimulatorH264EncoderFactory>,
    clock: SharedClock,
    subscribers: CompanionSubscribers,
    /// Its own recorder: the companion's frames never count in the lit panel's statistics.
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    state: Mutex<State>,
}

impl IosSimulatorCompanionTrack {
    /// The companion ends once its panel stops drawing for this long; the next drawing starts a
    /// new sequence.
    pub const IDLE: Duration = Duration::from_millis(1_500);

    pub fn new(
        media_queue: CallbackQueue,
        encoder_factory: Arc<dyn IosSimulatorH264EncoderFactory>,
        clock: SharedClock,
        subscribers: CompanionSubscribers,
    ) -> Arc<Self> {
        Arc::new(Self {
            media_queue,
            encoder_factory,
            clock,
            subscribers,
            metrics: Arc::default(),
            state: Mutex::new(State { force_keyframe: true, ..State::default() }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn handle(self: &Arc<Self>, frame: &IosSimulatorFramebuffer) {
        if frame.width == 0 || frame.height == 0 || (self.subscribers)().is_empty() {
            return;
        }
        let deadline = self.clock.now().saturating_add(Self::IDLE.as_nanos() as u64);
        let (first_of_idle, begin) = {
            let mut state = self.lock();
            state.latest = Some(frame.clone());
            let first = state.idle_deadline.replace(deadline).is_none();
            if state.in_flight {
                state.pending = Some(frame.clone());
                (first, false)
            } else {
                (first, true)
            }
        };
        if first_of_idle {
            LOG.debug(
                "Companion panel drawing",
                &[("width", LogValue::public(frame.width)), ("height", LogValue::public(frame.height))],
            );
            self.schedule_idle_check(Self::IDLE);
        }
        if begin {
            self.encode(frame);
        }
    }

    /// A subscriber lost the companion sequence: the next frame is a keyframe, and a static panel
    /// re-sends its last picture.
    pub fn request_keyframe(self: &Arc<Self>) {
        let frame = {
            let mut state = self.lock();
            state.force_keyframe = true;
            if state.in_flight || state.idle_deadline.is_none() { None } else { state.latest.clone() }
        };
        if let Some(frame) = frame {
            self.encode(&frame);
        }
    }

    /// The lit panel changed, the last subscriber left, or the hub stopped.
    pub fn reset(&self) {
        let encoder = {
            let mut state = self.lock();
            let next = State {
                epoch_raw_value: state.epoch_raw_value,
                encoder_generation: state.encoder_generation.wrapping_add(1),
                force_keyframe: true,
                ..State::default()
            };
            std::mem::replace(&mut *state, next).encoder
        };
        if let Some(encoder) = encoder {
            encoder.invalidate();
        }
    }

    fn schedule_idle_check(self: &Arc<Self>, after: Duration) {
        let Ok(when) = DispatchTime::try_from(after) else { return };
        let weak: Weak<Self> = Arc::downgrade(self);
        let scheduled = self.media_queue.after(when, move || {
            if let Some(track) = weak.upgrade() {
                track.check_idle();
            }
        });
        if scheduled.is_err() {
            LOG.debug("The companion panel's idle check could not be scheduled", &[]);
        }
    }

    fn check_idle(self: &Arc<Self>) {
        let now = self.clock.now();
        let Some(deadline) = self.lock().idle_deadline else { return };
        match deadline.checked_sub(now) {
            Some(remaining) if remaining > 0 => self.schedule_idle_check(Duration::from_nanos(remaining)),
            _ => self.reset(),
        }
    }

    /// The encoder for `frame`'s size, made anew when the size changed.
    fn encoder_for(&self, frame: &IosSimulatorFramebuffer) -> TrailResult<Arc<dyn IosSimulatorH264Encoding>> {
        let replaced = {
            let mut state = self.lock();
            match &state.encoder {
                Some(encoder) if state.width == frame.width && state.height == frame.height => {
                    return Ok(encoder.clone());
                }
                _ => state.encoder.take(),
            }
        };
        if let Some(replaced) = replaced {
            replaced.invalidate();
        }
        let encoder = self.encoder_factory.make_encoder(
            &self.media_queue,
            frame.width,
            frame.height,
            0,
            self.metrics.clone(),
            self.clock.clone(),
        )?;
        let mut state = self.lock();
        state.encoder = Some(encoder.clone());
        state.encoder_generation = state.encoder_generation.wrapping_add(1);
        state.width = frame.width;
        state.height = frame.height;
        state.epoch_raw_value = state.epoch_raw_value.wrapping_add(1);
        state.chunk_sequence = 0;
        state.force_keyframe = true;
        Ok(encoder)
    }

    fn encode(self: &Arc<Self>, frame: &IosSimulatorFramebuffer) {
        let prepared = self.encoder_for(frame).and_then(|encoder| {
            let mut state = self.lock();
            state.frame_sequence = state.frame_sequence.wrapping_add(1);
            state.in_flight = true;
            let force = std::mem::take(&mut state.force_keyframe);
            let epoch = ScreenStreamEpoch::new(state.epoch_raw_value)?;
            Ok((encoder, state.encoder_generation, epoch, state.frame_sequence, force))
        });
        let (encoder, generation, epoch, sequence, force) = match prepared {
            Ok(prepared) => prepared,
            Err(error) => {
                LOG.debug("Companion panel encoder unavailable", &[("cause", LogValue::error(&error))]);
                self.reset();
                return;
            }
        };
        let geometry = match native_geometry(frame) {
            Ok(geometry) => geometry,
            Err(error) => {
                LOG.debug("Companion panel frame has no geometry", &[("cause", LogValue::error(&error))]);
                self.lock().in_flight = false;
                return;
            }
        };
        let weak = Arc::downgrade(self);
        encoder.encode(
            frame,
            geometry,
            epoch,
            sequence,
            force,
            Box::new(move |result| {
                if let Some(track) = weak.upgrade() {
                    track.finish(result, generation);
                }
            }),
        );
    }

    fn finish(self: &Arc<Self>, result: TrailResult<IosSimulatorH264EncodingOutcome>, generation: u64) {
        let pending = {
            let mut state = self.lock();
            // A reset or a new size superseded this encode.
            if state.encoder_generation != generation {
                return;
            }
            state.in_flight = false;
            state.pending.take()
        };
        match result {
            Ok(IosSimulatorH264EncodingOutcome::Encoded(frame)) => {
                if let Err(error) = self.publish(*frame) {
                    LOG.debug("Companion panel chunk could not be published", &[("cause", LogValue::error(&error))]);
                }
            }
            Ok(IosSimulatorH264EncodingOutcome::Dropped | IosSimulatorH264EncodingOutcome::Unchanged) => {}
            Err(error) => {
                LOG.debug("Companion panel encode failed", &[("cause", LogValue::error(&error))]);
                self.reset();
                return;
            }
        }
        if let Some(pending) = pending {
            self.encode(&pending);
        }
    }

    fn publish(&self, frame: IosSimulatorH264EncodedFrame) -> TrailResult<()> {
        let count = if frame.decoder_configuration.is_some() { 2 } else { 1 };
        let first = {
            let mut state = self.lock();
            let first = state.chunk_sequence.wrapping_add(1);
            state.chunk_sequence = state.chunk_sequence.wrapping_add(count);
            first
        };
        let chunk = |kind, sequence, payload| {
            EncodedScreenChunk::new(
                kind,
                ScreenStreamCodec::H264,
                ScreenStreamFormat::Avcc,
                frame.epoch,
                sequence,
                frame.captured_at_monotonic_nanoseconds,
                frame.geometry,
                payload,
            )
        };
        let mut events = Vec::with_capacity(2);
        if let Some(configuration) = frame.decoder_configuration.clone() {
            events.push(ScreenStreamEvent::Companion(chunk(
                ScreenStreamChunkKind::Configuration,
                first,
                configuration,
            )?));
        }
        let kind = if frame.is_keyframe { ScreenStreamChunkKind::Keyframe } else { ScreenStreamChunkKind::Delta };
        events.push(ScreenStreamEvent::Companion(chunk(kind, first + count - 1, frame.payload.clone())?));
        for mailbox in (self.subscribers)() {
            for event in &events {
                mailbox.offer(event.clone());
            }
        }
        Ok(())
    }
}

/// The frame as it lies in the panel's native buffer: the client maps it straight onto its panel,
/// whichever way the guest draws the interface there.
fn native_geometry(frame: &IosSimulatorFramebuffer) -> TrailResult<ScreenGeometry> {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, frame.width as f64, frame.height as f64)?,
        Some(frame.pixel_size()?),
        1.0,
        None,
        None,
        None,
    )
}
