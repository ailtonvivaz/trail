//! Who consumes a hub: screen streams, visual observations, frame signals and videos.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use tokio::sync::oneshot;
use trail_base::{Buffering, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_ios_toolchain::LOG;
use trail_runtime::{
    PlatformVisualObservationSubscription, PlatformVisualSample, ScreenGeometry, ScreenVideoRequest,
    ScreenVideoStillness, ScreenVideoTimeline,
};
use trail_stream::PlatformScreenStreamSubscription;

use super::mailbox::BoundedScreenStreamMailbox;
use super::stream_hub::{HubCore, VisualOwner};
use super::visual_observation::{HubScreenStreamSubscription, HubVisualObservationSubscription};
use crate::video::{IosSimulatorVideoRecorder, RecorderAudio};
use trail_screen_recording::ScreenVideoSoundFiles;

impl HubCore {
    fn require_open(&self) -> TrailResult<()> {
        let state = self.lock();
        if !state.stopped {
            return Ok(());
        }
        Err(state
            .terminal_error
            .clone()
            .unwrap_or_else(|| TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator stream hub is closed.")))
    }

    pub(super) fn open_screen_stream(
        this: &Arc<Self>,
        geometry: ScreenGeometry,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        this.require_open()?;
        let cached = {
            let mut state = this.lock();
            state.declared_geometry = Some(geometry);
            state.latest_configuration.clone()
        };
        Self::apply_display_selection(this, geometry);
        let keyframes = Arc::downgrade(this);
        let companion = Arc::downgrade(this);
        let mailbox = Arc::new(BoundedScreenStreamMailbox::with(
            cached,
            this.clock.clone(),
            Arc::new(move || {
                if let Some(hub) = keyframes.upgrade() {
                    Self::request_keyframe(&hub);
                }
            }),
            Arc::new(move || {
                if let Some(hub) = companion.upgrade() {
                    let track = hub.companion.clone();
                    hub.media_queue.exec_async(move || track.request_keyframe());
                }
            }),
        ));
        let (identifier, count) = {
            let mut state = this.lock();
            let identifier = state.identifier();
            state.video_mailboxes.insert(identifier, mailbox.clone());
            (identifier, state.video_mailboxes.len())
        };
        this.metrics.set_active_subscriber_count(count);
        if let Err(error) = Self::ensure_source_running(this) {
            this.finish(Some(error.clone()));
            return Err(error);
        }
        mailbox.request_keyframe();
        Ok(Arc::new(HubScreenStreamSubscription {
            mailbox,
            hub: Arc::downgrade(this),
            identifier,
            cancelled: AtomicBool::new(false),
        }))
    }

    pub(super) fn open_visual_observation(
        this: &Arc<Self>,
        geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        this.require_open()?;
        let identifier = {
            let mut state = this.lock();
            state.declared_geometry = Some(geometry);
            let identifier = state.identifier();
            let owner = VisualOwner { minimum_sequence: state.frame_sequence.wrapping_add(1), waiter: None };
            state.visual_owners.insert(identifier, owner);
            identifier
        };
        Self::apply_display_selection(this, geometry);
        if let Err(error) = Self::ensure_source_running(this) {
            this.finish(Some(error.clone()));
            return Err(error);
        }
        this.source.request_current_frame();
        Ok(Box::new(HubVisualObservationSubscription {
            hub: Arc::downgrade(this),
            identifier,
            cancelled: AtomicBool::new(false),
        }))
    }

    pub(super) fn open_frame_changes(this: &Arc<Self>, geometry: ScreenGeometry) -> TrailResult<EventStream<()>> {
        this.require_open()?;
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let (identifier, declared) = {
            let mut state = this.lock();
            let declared = *state.declared_geometry.get_or_insert(geometry);
            (state.identifier(), declared)
        };
        let weak = Arc::downgrade(this);
        sender.on_termination(move |_| {
            if let Some(hub) = weak.upgrade() {
                Self::remove_frame_listener(&hub, identifier);
            }
        });
        this.lock().frame_listeners.insert(identifier, sender);
        Self::apply_display_selection(this, declared);
        if let Err(error) = Self::ensure_source_running(this) {
            this.lock().frame_listeners.remove(&identifier);
            this.stop_source_if_idle();
            return Err(error);
        }
        Ok(stream)
    }

    fn remove_frame_listener(this: &Arc<Self>, identifier: u64) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let listener = hub.lock().frame_listeners.remove(&identifier);
            // Dropped outside the lock: ending it runs the termination handler.
            drop(listener);
            hub.stop_source_if_idle();
        });
    }

    pub(super) fn open_clip(
        this: &Arc<Self>,
        geometry: ScreenGeometry,
        directory: &Path,
        sound_of_udid: Option<&str>,
        sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
    ) -> TrailResult<Arc<IosSimulatorVideoRecorder>> {
        this.require_open()?;
        // Zero is now: the picture on screen is asked for right after, so the video opens on it.
        let timeline = Arc::new(ScreenVideoTimeline::new(
            directory.join(ScreenVideoRequest::TIMELINE_FILENAME),
            this.clock.now(),
        )?);
        let stillness = Arc::new(ScreenVideoStillness::new());
        let audio = sound_of_udid.map(|_| {
            sound.map(|sinks| {
                RecorderAudio::new(sinks.make(directory, timeline.clone(), this.clock.clone(), stillness.clone()))
            })
        });
        let (identifier, declared) = {
            let mut state = this.lock();
            let declared = *state.declared_geometry.get_or_insert(geometry);
            (state.identifier(), declared)
        };
        let weak = Arc::downgrade(this);
        let recorder = IosSimulatorVideoRecorder::new(
            directory.to_owned(),
            timeline.clone(),
            this.media_queue.clone(),
            this.runtime.clone(),
            audio,
            stillness,
            Box::new(move || {
                if let Some(hub) = weak.upgrade() {
                    Self::remove_video_recorder(&hub, identifier);
                }
            }),
        );
        this.lock().video_recorders.insert(identifier, recorder.clone());
        Self::apply_display_selection(this, declared);
        if let Err(error) = Self::ensure_source_running(this) {
            this.lock().video_recorders.remove(&identifier);
            timeline.close();
            return Err(error);
        }
        // The video opens on the picture already on screen.
        this.source.request_current_frame();
        if let Some(udid) = sound_of_udid {
            recorder.start_audio(udid);
        }
        LOG.debug("Video recorder attached", &[]);
        Ok(recorder)
    }

    fn remove_video_recorder(this: &Arc<Self>, identifier: u64) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let recorder = hub.lock().video_recorders.remove(&identifier);
            drop(recorder);
            hub.stop_source_if_idle();
        });
    }

    pub(super) fn publish_visual_sample(&self, sample: PlatformVisualSample) {
        let waiters = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            state.latest_visual_sample = Some(sample.clone());
            let mut waiters = Vec::new();
            for owner in state.visual_owners.values_mut() {
                if sample.sequence < owner.minimum_sequence {
                    continue;
                }
                owner.minimum_sequence = 0;
                waiters.extend(owner.waiter.take());
            }
            waiters
        };
        for (_, waiter) in waiters {
            // A caller that stopped waiting dropped the other end.
            let _ = waiter.send(Ok(sample.clone()));
        }
    }

    pub(super) async fn latest_visual_sample(self: &Arc<Self>, identifier: u64) -> TrailResult<PlatformVisualSample> {
        let closed = || TrailError::new(TrailErrorCode::Cancelled, "The visual observation subscription is closed.");
        let (wait, receiver) = {
            let mut state = self.lock();
            if state.stopped {
                return Err(state.terminal_error.clone().unwrap_or_else(|| {
                    TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator stream hub is closed.")
                }));
            }
            let wait = state.identifier();
            let latest = state.latest_visual_sample.clone();
            let Some(owner) = state.visual_owners.get_mut(&identifier) else { return Err(closed()) };
            if let Some(sample) = latest
                && sample.sequence >= owner.minimum_sequence
            {
                owner.minimum_sequence = 0;
                return Ok(sample);
            }
            if owner.waiter.is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "A visual subscription supports only one pending latest call.",
                ));
            }
            let (sender, receiver) = oneshot::channel();
            owner.waiter = Some((wait, sender));
            (wait, receiver)
        };
        let _abandoned = VisualWait { hub: self, owner: identifier, wait };
        receiver.await.unwrap_or_else(|_| Err(closed()))
    }

    pub(super) fn request_keyframe(this: &Arc<Self>) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let should_request = {
                let mut state = hub.lock();
                if state.stopped || state.video_mailboxes.is_empty() {
                    return;
                }
                state.force_keyframe = true;
                state.force_keyframe_needs_confirmation = true;
                !std::mem::replace(&mut state.keyframe_capture_requested, true)
            };
            if should_request {
                hub.source.request_current_frame();
            }
        });
    }

    pub(super) fn remove_video_subscriber(this: &Arc<Self>, identifier: u64) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let (encoder, count, became_empty) = {
                let mut state = hub.lock();
                state.video_mailboxes.remove(&identifier);
                if state.video_mailboxes.is_empty() {
                    state.pending_frame = None;
                    state.latest_configuration = None;
                    state.force_keyframe = true;
                    state.force_keyframe_needs_confirmation = true;
                    state.encoder_generation = state.encoder_generation.wrapping_add(1);
                    state.in_flight_encoder_generation = None;
                    (state.encoder.take(), 0, true)
                } else {
                    (None, state.video_mailboxes.len(), false)
                }
            };
            hub.metrics.set_active_subscriber_count(count);
            if became_empty {
                hub.metrics.set_active_encoder(false);
                hub.metrics.set_encode_in_flight(false);
                hub.metrics.set_pending_frame(false);
            }
            if let Some(encoder) = encoder {
                encoder.invalidate();
            }
            if became_empty {
                hub.companion.reset();
            }
            hub.stop_source_if_idle();
        });
    }

    pub(super) fn remove_visual_subscriber(this: &Arc<Self>, identifier: u64) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let waiter = {
                let mut state = hub.lock();
                let owner = state.visual_owners.remove(&identifier);
                if state.visual_owners.is_empty() {
                    state.latest_visual_sample = None;
                }
                owner.and_then(|owner| owner.waiter)
            };
            if let Some((_, waiter)) = waiter {
                // A caller that stopped waiting dropped the other end.
                let _ = waiter.send(Err(TrailError::new(
                    TrailErrorCode::Cancelled,
                    "The visual observation subscription was cancelled.",
                )));
            }
            hub.stop_source_if_idle();
        });
    }
}

/// Frees the owner's wait when its caller stops waiting.
struct VisualWait<'a> {
    hub: &'a HubCore,
    owner: u64,
    wait: u64,
}

impl Drop for VisualWait<'_> {
    fn drop(&mut self) {
        let mut state = self.hub.lock();
        if let Some(owner) = state.visual_owners.get_mut(&self.owner)
            && owner.waiter.as_ref().is_some_and(|(wait, _)| *wait == self.wait)
        {
            owner.waiter = None;
        }
    }
}
