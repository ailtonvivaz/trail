//! A framebuffer frame's way to the subscribers: geometry, admission, encoding and publication.

use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{FrameEvidence, ScreenGeometry, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamFormat,
    ScreenStreamSaturating, ScreenStreamStatistics,
};

use super::framebuffer::IosSimulatorFramebuffer;
use super::framebuffer_source::IosSimulatorFramebufferSource;
use super::h264_encoder::{IosSimulatorH264EncodedFrame, IosSimulatorH264EncodingOutcome};
use super::mailbox::BoundedScreenStreamMailbox;
use super::stream_hub::{HubCore, IosSimulatorStreamHub, PendingFrame};
use super::visual_sampler::IosSimulatorVisualSampler;
use crate::screenshot_provider::IosSimulatorScreenshotPngEncoder;
use crate::video::IosSimulatorVideoRecorder;

const STATISTICS_MINIMUM_FRAMES: u64 = 30;
const STATISTICS_MINIMUM_NANOSECONDS: u64 = 500_000_000;

fn milliseconds_between(start: u64, end: u64) -> u64 {
    end.saturating_sub(start) / 1_000_000
}

struct FrameContext {
    pending: PendingFrame,
    needs_visual_sample: bool,
    to_resynchronize: Vec<Arc<BoundedScreenStreamMailbox>>,
    geometry_changed: bool,
    recorders: Vec<Arc<IosSimulatorVideoRecorder>>,
}

impl HubCore {
    /// Takes the next frame's place in the stream; `None` while there is no geometry to publish
    /// it under.
    fn frame_context(&self, frame: &IosSimulatorFramebuffer) -> TrailResult<Option<FrameContext>> {
        let mut replaced_encoder = None;
        let context =
            {
                let mut state = self.lock();
                let Some(declared) = state.declared_geometry.filter(|_| !state.stopped) else { return Ok(None) };
                let geometry = IosSimulatorStreamHub::geometry(frame, &declared)?;
                let quarter_turns = IosSimulatorScreenshotPngEncoder::upright_quarter_turns(frame, &declared);
                state.keyframe_capture_requested = false;
                let geometry_changed = state.current_geometry != Some(geometry) || state.quarter_turns != quarter_turns;
                let mut to_resynchronize = Vec::new();
                if geometry_changed {
                    LOG.debug(
                        "Stream geometry changed",
                        &[
                            ("frameWidth", LogValue::public(frame.width)),
                            ("frameHeight", LogValue::public(frame.height)),
                            (
                                "upright",
                                LogValue::private(declared.pixel_size.map_or_else(
                                    || "none".to_owned(),
                                    |size| format!("{}x{}", size.width, size.height),
                                )),
                            ),
                            (
                                "contentRotation",
                                LogValue::public(declared.display.map_or(-1, |display| display.content_rotation)),
                            ),
                            ("quarterTurns", LogValue::public(quarter_turns)),
                        ],
                    );
                    state.epoch_raw_value = state.epoch_raw_value.checked_add(1).ok_or_else(|| {
                        TrailError::new(
                            TrailErrorCode::HostTransportUnavailable,
                            "The iOS Simulator stream epoch exhausted its sequence space.",
                        )
                    })?;
                    state.quarter_turns = quarter_turns;
                    state.current_geometry = Some(geometry);
                    state.latest_configuration = None;
                    state.encoded_chunk_sequence = 0;
                    state.encoded_frame_count = 0;
                    state.last_statistics_encoded_frame_count = 0;
                    state.last_statistics_at = None;
                    state.emitted_initial_statistics = false;
                    state.force_keyframe = true;
                    state.force_keyframe_needs_confirmation = true;
                    state.encoder_generation = state.encoder_generation.wrapping_add(1);
                    replaced_encoder = state.encoder.take();
                    to_resynchronize = state.video_mailboxes.values().cloned().collect();
                } else {
                    state.current_geometry = Some(geometry);
                }
                state.frame_sequence = state.frame_sequence.checked_add(1).ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The iOS Simulator frame sequence exhausted its sequence space.",
                    )
                })?;
                let epoch = ScreenStreamEpoch::new(state.epoch_raw_value)?;
                FrameContext {
                    pending: PendingFrame {
                        frame: frame.clone(),
                        geometry,
                        quarter_turns,
                        epoch,
                        sequence: state.frame_sequence,
                    },
                    needs_visual_sample: !state.visual_owners.is_empty(),
                    to_resynchronize,
                    geometry_changed,
                    recorders: state.video_recorders.values().cloned().collect(),
                }
            };
        if let Some(encoder) = replaced_encoder {
            encoder.invalidate();
        }
        Ok(Some(context))
    }

    /// Runs on the media queue.
    pub(super) fn handle(this: &Arc<Self>, frame: IosSimulatorFramebuffer) {
        if frame.width == 0 || frame.height == 0 {
            this.finish(Some(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator emitted an invalid framebuffer size.",
            )));
            return;
        }
        let context = match this.frame_context(&frame) {
            Ok(Some(context)) => context,
            Ok(None) => return,
            Err(error) => {
                if error.code != TrailErrorCode::Cancelled {
                    this.finish(Some(error));
                }
                return;
            }
        };
        let pending = context.pending;
        this.metrics.begin_epoch(pending.epoch);
        this.metrics.record_captured_frame(pending.epoch);
        if context.geometry_changed {
            this.metrics.set_active_encoder(false);
        }
        for mailbox in &context.to_resynchronize {
            mailbox.await_next_synchronization_point();
        }
        for listener in this.lock().frame_listeners.values() {
            // A listener that ended removes itself.
            let _ = listener.send(());
        }
        if context.needs_visual_sample {
            match IosSimulatorVisualSampler::sample(&frame, pending.geometry, pending.epoch, pending.sequence) {
                Ok(sample) => this.publish_visual_sample(sample),
                Err(error) => {
                    this.finish(Some(error));
                    return;
                }
            }
        }
        for recorder in &context.recorders {
            recorder.record(&frame);
            recorder.record_geometry(pending.geometry, pending.quarter_turns, frame.captured_at_monotonic_nanoseconds);
        }
        Self::admit_for_encoding(this, pending);
    }

    fn admit_for_encoding(this: &Arc<Self>, frame: PendingFrame) {
        let admission = {
            let mut state = this.lock();
            if state.stopped || state.video_mailboxes.is_empty() {
                None
            } else if state.in_flight_encoder_generation.is_some() {
                let replaced = state.pending_frame.replace(frame.clone()).is_some();
                Some((false, replaced))
            } else {
                state.pending_frame = None;
                Some((true, false))
            }
        };
        let Some((should_begin, replaced)) = admission else {
            // Nothing is encoded (no video subscriber): the frame still proves the source lives.
            this.note_watchdog_frame(FrameEvidence::Liveness);
            this.metrics.set_pending_frame(false);
            return;
        };
        if !should_begin {
            this.metrics.record_coalesced_frame(frame.epoch, replaced);
            this.metrics.set_pending_frame(true);
            return;
        }
        this.metrics.set_pending_frame(false);
        Self::begin_encoding(this, frame);
    }

    fn begin_encoding(this: &Arc<Self>, frame: PendingFrame) {
        let existing = this.lock().encoder.clone();
        let encoder = match existing {
            Some(encoder) => encoder,
            None => {
                let asked_at = this.clock.now();
                let created = this.encoder_factory.make_encoder(
                    &this.media_queue,
                    frame.frame.width,
                    frame.frame.height,
                    frame.quarter_turns,
                    this.metrics.clone(),
                    this.clock.clone(),
                );
                match created {
                    Ok(created) => {
                        // The Mac can take most of a second to start its video encoder when nothing used it lately.
                        LOG.debug(
                            "Video encoder created",
                            &[("milliseconds", LogValue::public(milliseconds_between(asked_at, this.clock.now())))],
                        );
                        {
                            let mut state = this.lock();
                            state.encoder_generation = state.encoder_generation.wrapping_add(1);
                            state.encoder = Some(created.clone());
                        }
                        this.metrics.set_active_encoder(true);
                        created
                    }
                    Err(error) => {
                        this.finish(Some(error));
                        return;
                    }
                }
            }
        };
        let (generation, force_keyframe, confirmation) = {
            let mut state = this.lock();
            if state.stopped || state.video_mailboxes.is_empty() {
                return;
            }
            let generation = state.encoder_generation;
            state.in_flight_encoder_generation = Some(generation);
            let force = std::mem::take(&mut state.force_keyframe);
            let needs_confirmation = std::mem::take(&mut state.force_keyframe_needs_confirmation);
            (generation, force, force && needs_confirmation)
        };
        this.metrics.set_encode_in_flight(true);
        if let Some(waited) = this.clock.now().checked_sub(frame.frame.captured_at_monotonic_nanoseconds) {
            this.metrics.record_capture_to_encode_start(frame.epoch, waited);
        }
        let weak = Arc::downgrade(this);
        encoder.encode(
            &frame.frame,
            frame.geometry,
            frame.epoch,
            frame.sequence,
            force_keyframe,
            Box::new(move |result| {
                if let Some(hub) = weak.upgrade() {
                    Self::finish_encoding(&hub, result, generation, confirmation);
                }
            }),
        );
    }

    fn finish_encoding(
        this: &Arc<Self>,
        result: TrailResult<IosSimulatorH264EncodingOutcome>,
        generation: u64,
        request_confirmation: bool,
    ) {
        let (deliver, pending) = {
            let mut state = this.lock();
            if state.in_flight_encoder_generation != Some(generation) {
                return;
            }
            state.in_flight_encoder_generation = None;
            let deliver = !state.stopped && state.encoder_generation == generation && !state.video_mailboxes.is_empty();
            (deliver, state.pending_frame.take())
        };
        this.metrics.set_encode_in_flight(false);
        this.metrics.set_pending_frame(false);

        let mut published_keyframe = false;
        if deliver {
            match result {
                Err(error) => {
                    this.finish(Some(error));
                    return;
                }
                Ok(IosSimulatorH264EncodingOutcome::Dropped | IosSimulatorH264EncodingOutcome::Unchanged) => {
                    this.note_watchdog_frame(FrameEvidence::Liveness);
                }
                Ok(IosSimulatorH264EncodingOutcome::Encoded(frame)) => {
                    let is_keyframe = frame.is_keyframe;
                    if let Err(error) = this.publish(*frame) {
                        this.finish(Some(error));
                        return;
                    }
                    published_keyframe = is_keyframe;
                    // A keyframe may only repeat the picture for a new decoder; a delta is new picture.
                    this.note_watchdog_frame(if is_keyframe {
                        FrameEvidence::Liveness
                    } else {
                        FrameEvidence::Picture
                    });
                }
            }
        }

        if request_confirmation && published_keyframe {
            let should_request = {
                let mut state = this.lock();
                if state.stopped || state.encoder_generation != generation || state.video_mailboxes.is_empty() {
                    false
                } else {
                    state.force_keyframe = true;
                    pending.is_none() && !std::mem::replace(&mut state.keyframe_capture_requested, true)
                }
            };
            if should_request {
                this.source.request_current_frame();
            }
        }
        if let Some(pending) = pending {
            Self::admit_for_encoding(this, pending);
        }
    }

    fn publish(&self, frame: IosSimulatorH264EncodedFrame) -> TrailResult<()> {
        let kind = if frame.is_keyframe { ScreenStreamChunkKind::Keyframe } else { ScreenStreamChunkKind::Delta };
        let (configuration_payload, first_sequence, required) = {
            let mut state = self.lock();
            let payload = frame.decoder_configuration.clone().or_else(|| {
                state
                    .latest_configuration
                    .as_ref()
                    .filter(|latest| frame.is_keyframe && latest.epoch == frame.epoch)
                    .map(|latest| latest.payload.clone())
            });
            let required: u64 = if payload.is_some() { 2 } else { 1 };
            let last = state.encoded_chunk_sequence.checked_add(required).ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The encoded screen chunk sequence exhausted its sequence space.",
                )
            })?;
            let first = state.encoded_chunk_sequence + 1;
            state.encoded_chunk_sequence = last;
            (payload, first, required)
        };
        let make = |kind, sequence, payload| {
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
        let chunk = make(kind, first_sequence + required - 1, frame.payload.clone())?;
        let mailboxes: Vec<_> = self.lock().video_mailboxes.values().cloned().collect();
        if let Some(payload) = configuration_payload {
            let configuration = make(ScreenStreamChunkKind::Configuration, first_sequence, payload)?;
            self.lock().latest_configuration = Some(configuration.clone());
            for mailbox in &mailboxes {
                mailbox.offer_synchronization_point(configuration.clone(), chunk.clone());
            }
        } else {
            for mailbox in &mailboxes {
                mailbox.offer(ScreenStreamEvent::Chunk(chunk.clone()));
            }
        }
        self.metrics.record_encoded_frame(frame.epoch, frame.payload.len(), frame.is_keyframe);

        let sampled_at = self.clock.now();
        let (publish_statistics, is_first_picture) = {
            let mut state = self.lock();
            state.encoded_frame_count = ScreenStreamSaturating::increment(state.encoded_frame_count);
            let due = if state.emitted_initial_statistics {
                state.encoded_frame_count - state.last_statistics_encoded_frame_count >= STATISTICS_MINIMUM_FRAMES
                    && state.last_statistics_at.is_some_and(|last| {
                        sampled_at.checked_sub(last).is_some_and(|since| since >= STATISTICS_MINIMUM_NANOSECONDS)
                    })
            } else {
                frame.is_keyframe
            };
            let is_first_picture = due && !state.emitted_initial_statistics;
            if due {
                state.emitted_initial_statistics = true;
                state.last_statistics_encoded_frame_count = state.encoded_frame_count;
                state.last_statistics_at = Some(sampled_at);
            }
            (due, is_first_picture)
        };
        if is_first_picture {
            LOG.debug(
                "Stream sent its first picture",
                &[(
                    "millisecondsSinceFrame",
                    LogValue::public(milliseconds_between(frame.captured_at_monotonic_nanoseconds, sampled_at)),
                )],
            );
        }
        if publish_statistics {
            let producer = self.metrics.snapshot(frame.epoch);
            for mailbox in &mailboxes {
                let statistics =
                    ScreenStreamStatistics::new(sampled_at, frame.epoch, producer, mailbox.statistics_snapshot());
                mailbox.offer(ScreenStreamEvent::Statistics(Box::new(statistics)));
            }
        }
        Ok(())
    }
}

impl IosSimulatorStreamHub {
    /// Published stream geometry is always upright (viewport and pixels as the user sees them)
    /// and keeps the declared `display`, whose native buffer and rotation describe the panel's
    /// digitizer space. A frame is either already upright (its shape matches the declared upright
    /// pixels) or the panel's native buffer, which the encoder turns upright by
    /// `display.content_rotation`: the encoded stream is always upright.
    pub fn geometry(frame: &IosSimulatorFramebuffer, declared: &ScreenGeometry) -> TrailResult<ScreenGeometry> {
        let (width, height) = (frame.width as i64, frame.height as i64);
        let exact = declared.pixel_size.is_some_and(|size| size.width == width && size.height == height);
        if exact {
            return Ok(*declared);
        }
        let (upright_width, upright_height, display) = match (declared.display, declared.pixel_size) {
            (Some(display), Some(upright)) => {
                let tolerance = IosSimulatorFramebufferSource::PANEL_SIZE_TOLERANCE;
                let frame_is_upright =
                    (upright.width - width).abs() <= tolerance && (upright.height - height).abs() <= tolerance;
                if !frame_is_upright && display.content_rotation % 2 == 1 {
                    (height, width, Some(display))
                } else {
                    (width, height, Some(display))
                }
            }
            _ => (width, height, None),
        };
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, upright_width as f64 / declared.scale, upright_height as f64 / declared.scale)?,
            Some(trail_runtime::ScreenPixelSize::new(upright_width, upright_height)?),
            declared.scale,
            declared.device_physical_orientation,
            display,
            None,
        )
    }
}
