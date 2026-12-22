//! The hub's framebuffer source: which panel it follows, when it runs, and how it ends.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    FrameEvidence, ProbeVerdict, ScreenGeometry, ScreenStreamStallReason, ScreenStreamStallTiming, ScreenStreamWatchdog,
};
use trail_stream::ScreenStreamTerminal;

use super::framebuffer::IosSimulatorFramebuffer;
use super::stream_hub::HubCore;

/// Minimum spacing between lit-panel resolutions triggered by unselected-panel damage. A fold
/// animates the newly lit panel for longer than this, so a resolution that ran before SpringBoard
/// switched is followed by another one.
const DISPLAY_RESOLUTION_INTERVAL: Duration = Duration::from_millis(400);
/// Minimum spacing between repeated unselected-panel draw notifications for the same size; the
/// first frame of a panel notifies immediately.
const PANEL_DRAW_NOTIFY_INTERVAL: Duration = Duration::from_millis(250);

fn stall_reason_name(reason: ScreenStreamStallReason) -> &'static str {
    match reason {
        ScreenStreamStallReason::ProbeUnanswered => "probeUnanswered",
        ScreenStreamStallReason::ScreenDiffers => "screenDiffers",
    }
}

impl HubCore {
    fn notify_panel_draw(&self, frame: &IosSimulatorFramebuffer) {
        let size = match frame.pixel_size() {
            Ok(size) => size,
            Err(error) => {
                LOG.debug(
                    "Unselected panel draw not reported; frame size invalid",
                    &[
                        ("width", LogValue::public(frame.width)),
                        ("height", LogValue::public(frame.height)),
                        ("code", LogValue::error(&error)),
                    ],
                );
                return;
            }
        };
        let now = self.clock.now();
        let observer = {
            let mut state = self.lock();
            let Some(observer) = state.panel_draw_observer.clone().filter(|_| !state.stopped) else { return };
            if let Some((last_size, last)) = state.last_panel_draw
                && last_size == size
                && u128::from(now.wrapping_sub(last)) < PANEL_DRAW_NOTIFY_INTERVAL.as_nanos()
            {
                return;
            }
            state.last_panel_draw = Some((size, now));
            observer
        };
        observer(size);
    }

    /// Runs on the media queue.
    pub(super) fn apply_display_selection(this: &Arc<Self>, geometry: ScreenGeometry) {
        let previous = this.lock().selected_native_size;
        let Some(display) = geometry.display.filter(|display| display.is_foldable()) else {
            this.lock().selected_native_size = None;
            this.source.observe_unselected_frames(None);
            this.companion.reset();
            this.source.select(None, None);
            return;
        };
        this.lock().selected_native_size = Some(display.native_pixel_size);
        // The panel that was the companion is the lit one now: the other one starts its own.
        if previous != Some(display.native_pixel_size) {
            this.companion.reset();
            this.lock().last_panel_draw = None;
        }
        let weak = Arc::downgrade(this);
        this.source.observe_unselected_frames(Some(Arc::new(move |frame| {
            let Some(hub) = weak.upgrade() else { return };
            hub.notify_panel_draw(&frame);
            hub.companion.handle(&frame);
            // The panel going dark is part of the video too (both draw for about a second).
            let recorders: Vec<_> = hub.lock().video_recorders.values().cloned().collect();
            for recorder in recorders {
                recorder.record(&frame);
            }
        })));
        let weak = Arc::downgrade(this);
        this.source.select(
            Some(display.native_pixel_size),
            Some(Arc::new(move || {
                if let Some(hub) = weak.upgrade() {
                    Self::request_display_resolution(&hub, false);
                }
            })),
        );
    }

    pub(super) fn request_display_resolution(this: &Arc<Self>, force: bool) {
        let now = this.clock.now();
        let resolver = {
            let mut state = this.lock();
            // Panel damage re-resolves a foldable's lit panel; a forced resolution (a turn) runs
            // for any device, so a turned single display streams upright too.
            let foldable = state
                .declared_geometry
                .and_then(|geometry| geometry.display)
                .is_some_and(|display| display.is_foldable());
            let Some(resolver) = state.display_resolver.clone().filter(|_| !state.stopped && (force || foldable))
            else {
                return;
            };
            if state.display_resolution_in_flight {
                state.display_resolution_pending = true;
                return;
            }
            if !force
                && let Some(last) = state.last_display_resolution_at
                && u128::from(now.wrapping_sub(last)) < DISPLAY_RESOLUTION_INTERVAL.as_nanos()
            {
                return;
            }
            state.display_resolution_in_flight = true;
            state.last_display_resolution_at = Some(now);
            resolver
        };
        let weak = Arc::downgrade(this);
        let queue = this.media_queue.clone();
        this.runtime.spawn(async move {
            let resolved = match resolver().await {
                Ok(resolved) => Some(resolved),
                Err(error) => {
                    LOG.debug(
                        "Lit-panel resolution for the screen stream failed",
                        &[("cause", LogValue::error(&error))],
                    );
                    None
                }
            };
            queue.exec_async(move || {
                let Some(hub) = weak.upgrade() else { return };
                let again = {
                    let mut state = hub.lock();
                    state.display_resolution_in_flight = false;
                    if let Some(resolved) = resolved
                        && !state.stopped
                    {
                        state.declared_geometry = Some(resolved);
                    }
                    std::mem::take(&mut state.display_resolution_pending)
                };
                if let Some(resolved) = resolved {
                    Self::apply_display_selection(&hub, resolved);
                    // A turned single display may not draw again for a while: the frame on screen
                    // is sent again under the resolved geometry, so the stream turns at once.
                    if !resolved.display.is_some_and(|display| display.is_foldable()) {
                        hub.source.request_current_frame();
                    }
                }
                if again {
                    Self::request_display_resolution(&hub, false);
                }
            });
        });
    }

    /// Runs on the media queue.
    pub(super) fn ensure_source_running(this: &Arc<Self>) -> TrailResult<()> {
        if std::mem::replace(&mut this.lock().source_running, true) {
            return Ok(());
        }
        let frames = Arc::downgrade(this);
        let terminal = Arc::downgrade(this);
        let started = this.source.start(
            Arc::new(move |frame| {
                if let Some(hub) = frames.upgrade() {
                    Self::handle(&hub, frame);
                }
            }),
            Arc::new(move |error| {
                if let Some(hub) = terminal.upgrade() {
                    hub.finish(Some(error));
                }
            }),
        );
        match started {
            Ok(()) => {
                this.metrics.set_active_source(true);
                Self::start_watchdog(this);
                Ok(())
            }
            Err(error) => {
                this.lock().source_running = false;
                this.metrics.set_active_source(false);
                Err(error)
            }
        }
    }

    /// Frame-silence watchdog. A still screen sends no frames, so after a silence the probe
    /// re-reads the live framebuffer: the encoder then says whether the picture differs from the
    /// last one sent (`unchanged` = a still screen) or the source says nothing at all. A different
    /// picture, or no answer, restarts the source in place (`restart_source`).
    fn start_watchdog(this: &Arc<Self>) {
        let probe = Arc::downgrade(this);
        let restart = Arc::downgrade(this);
        let watchdog = Arc::new(ScreenStreamWatchdog::new(
            ScreenStreamStallTiming::IOS_SIMULATOR,
            this.clock.clone(),
            Arc::new(move || {
                if let Some(hub) = probe.upgrade() {
                    hub.source.request_current_frame();
                }
                Box::pin(async { None::<ProbeVerdict> })
            }),
            Arc::new(move |reason| {
                if let Some(hub) = restart.upgrade() {
                    Self::restart_source(&hub, reason);
                }
            }),
        ));
        let replaced = this.lock().watchdog.replace(watchdog.clone());
        if let Some(replaced) = replaced {
            replaced.stop();
        }
        let _runtime = this.runtime.enter();
        watchdog.start();
    }

    pub(super) fn note_watchdog_frame(&self, evidence: FrameEvidence) {
        let watchdog = self.lock().watchdog.clone();
        if let Some(watchdog) = watchdog {
            watchdog.note_frame(evidence);
        }
    }

    fn restart_source(this: &Arc<Self>, reason: ScreenStreamStallReason) {
        let weak = Arc::downgrade(this);
        this.media_queue.exec_async(move || {
            let Some(hub) = weak.upgrade() else { return };
            let (watchdog, geometry) = {
                let mut state = hub.lock();
                if state.stopped || !state.source_running {
                    return;
                }
                state.source_running = false;
                state.force_keyframe = true;
                state.force_keyframe_needs_confirmation = true;
                state.keyframe_capture_requested = false;
                (state.watchdog.take(), state.declared_geometry)
            };
            LOG.debug(
                "Screen source restarting after a stall",
                &[("reason", LogValue::public(stall_reason_name(reason)))],
            );
            if let Some(watchdog) = watchdog {
                watchdog.stop();
            }
            hub.source.stop();
            hub.metrics.set_active_source(false);
            if let Some(geometry) = geometry {
                Self::apply_display_selection(&hub, geometry);
            }
            if let Err(error) = Self::ensure_source_running(&hub) {
                LOG.debug(
                    "Screen source restart failed; ending the stream for a client reconnect",
                    &[("reason", LogValue::public(stall_reason_name(reason))), ("code", LogValue::error(&error))],
                );
                hub.finish(Some(error));
            }
        });
    }

    pub(super) fn stop_source_if_idle(&self) {
        let watchdog = {
            let mut state = self.lock();
            if !(state.video_mailboxes.is_empty()
                && state.visual_owners.is_empty()
                && state.video_recorders.is_empty()
                && state.frame_listeners.is_empty()
                && state.source_running)
            {
                return;
            }
            state.source_running = false;
            state.watchdog.take()
        };
        if let Some(watchdog) = watchdog {
            watchdog.stop();
        }
        self.source.stop();
        self.metrics.set_active_source(false);
    }

    /// Ends the hub once, for good. Runs on the media queue.
    pub(super) fn finish(&self, error: Option<TrailError>) {
        LOG.notice(
            "Screen stream hub finishing",
            &[
                ("code", LogValue::private(error.as_ref().map_or("none", |error| error.code.as_str()))),
                ("message", LogValue::private(error.as_ref().map_or("", |error| error.message.as_str()))),
            ],
        );
        let (mailboxes, waiters, encoder, source_running, listeners, watchdog, recorders) = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            state.stopped = true;
            state.terminal_error.clone_from(&error);
            state.latest_visual_sample = None;
            state.latest_configuration = None;
            state.pending_frame = None;
            state.in_flight_encoder_generation = None;
            state.encoder_generation = state.encoder_generation.wrapping_add(1);
            (
                std::mem::take(&mut state.video_mailboxes),
                std::mem::take(&mut state.visual_owners),
                state.encoder.take(),
                std::mem::replace(&mut state.source_running, false),
                std::mem::take(&mut state.frame_listeners),
                state.watchdog.take(),
                // A video's owner stops it and still gets its files closed.
                std::mem::take(&mut state.video_recorders),
            )
        };
        drop(recorders);
        self.metrics.set_active_subscriber_count(0);
        self.metrics.set_active_source(false);
        self.metrics.set_active_encoder(false);
        self.metrics.set_encode_in_flight(false);
        self.metrics.set_pending_frame(false);
        if let Some(encoder) = encoder {
            encoder.invalidate();
        }
        if let Some(watchdog) = watchdog {
            watchdog.stop();
        }
        self.companion.reset();
        if source_running {
            self.source.stop();
        }
        for mailbox in mailboxes.values() {
            match &error {
                Some(error) => mailbox.finish(ScreenStreamTerminal::producer_failure(error.clone())),
                None => trail_stream::PlatformScreenStreamSubscription::cancel(&**mailbox),
            }
        }
        let visual_error = error.unwrap_or_else(|| {
            TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator stream hub was shut down.")
        });
        for (_, waiter) in waiters.into_values().filter_map(|owner| owner.waiter) {
            // A caller that stopped waiting dropped the other end.
            let _ = waiter.send(Err(visual_error.clone()));
        }
        for listener in listeners.into_values() {
            listener.finish();
        }
    }
}
