//! A Session's long screen operations: the screen streams its mirrors watch and the videos it
//! records. Each is a long operation of the lease that opened it: releasing the lease or retiring
//! the generation ends it.

use std::sync::Arc;

use tokio::task::JoinHandle;
use trail_base::{
    Buffering, EventStream, TrailError, TrailErrorCode, TrailResult, Yielded, event_stream, run_to_completion,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    GenerationToken, PlatformScreenVideoRecording, ScreenTouchEvent, ScreenTouchHub, ScreenVideo,
    ScreenVideoConnection, ScreenVideoContinuation, ScreenVideoEnding, ScreenVideoMedia, ScreenVideoRequest,
    ScreenVideoStop, ScreenVideoTermination, ScreenVideoTimeline,
};
use trail_stream::{
    RuntimeLifecycleTerminalReason, ScreenStream, ScreenStreamOutputConnection, ScreenStreamTerminal,
    ScreenStreamTerminalDisposition,
};

use super::lifecycle::Retire;
use super::{LeaseIdentity, LeaseRecord, LongOperationRecord, Phase, SessionSlot, terminal_reason};

static LOG: Logger = Logger::new(Area::Runtime, "stream");

fn screen_stream_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Screen stream output is unavailable for this Session.")
        .detail("capability", "screenStream")
}

fn screen_video_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This Session's screen cannot be recorded.")
        .detail("capability", "screenVideo")
}

/// The touches of the stream `stream_id`, as the hub hands them over: the newest kept when its
/// reader lags, ended when the stream unsubscribes.
fn touch_feed(hub: &ScreenTouchHub, stream_id: &str, lease_id: &str) -> EventStream<ScreenTouchEvent> {
    let (sender, touches) = event_stream(Buffering::Newest(ScreenTouchHub::CAPACITY));
    let mut subscription = hub.subscribe(stream_id, lease_id);
    tokio::spawn(async move {
        while let Some(event) = subscription.next().await {
            if let Yielded::Terminated(_) = sender.send(event) {
                // Nobody reads the touches any more; the hub forgets the subscription once it is
                // dropped here.
                return;
            }
        }
    });
    touches
}

/// What a suspended recording leaves to the next Session: `None` when it cannot continue.
async fn continuation_of(
    suspension: JoinHandle<Option<Arc<dyn ScreenVideoContinuation>>>,
) -> Option<Arc<dyn ScreenVideoContinuation>> {
    match suspension.await {
        Ok(continuation) => continuation,
        Err(error) => {
            // The provider's suspension did not finish (a panic, or the runtime shutting down):
            // there is nothing to go on with, so the recording is stopped with its files closed.
            LOG.debug(
                "screen_video_suspension_lost",
                &[("panicked", LogValue::public(error.is_panic())), ("cause", LogValue::error(&error))],
            );
            None
        }
    }
}

/// Stops a recording for good: its files closed and readable.
async fn finish_recording(
    recording: &dyn PlatformScreenVideoRecording,
    timeline: &ScreenVideoTimeline,
) -> ScreenVideoMedia {
    let media = recording.stop().await;
    timeline.close();
    media
}

impl SessionSlot {
    pub(crate) async fn open_screen_stream(&self, lease: &LeaseIdentity) -> TrailResult<ScreenStream> {
        let output =
            self.output_in::<dyn ScreenStreamOutputConnection>(&self.lock(), lease, screen_stream_unavailable)?;
        let subscription = match output.output.open_screen_stream().await {
            Ok(subscription) => subscription,
            Err(error) => return Err(self.handle_stream_failure(error, &output.token, &output.owner).await),
        };

        // Nothing awaits from here until the stream is registered: a caller that leaves cannot
        // leave a subscription behind that nobody cancels.
        let (operation_id, touches) = {
            let mut state = self.lock();
            let current = match (state.phase, state.ready.as_mut()) {
                (Phase::Ready, Some(context))
                    if context.token == output.token && context.leases.contains_key(&lease.lease_id) =>
                {
                    Some(context)
                }
                _ => None,
            };
            let Some(context) = current else {
                drop(state);
                subscription.cancel();
                return Err(self.stale_session_error());
            };
            let operation_id = self.make_id("stream");
            let touches = touch_feed(&self.touch_hub, &operation_id, &lease.lease_id);
            let cancel = {
                let (subscription, hub, operation_id) =
                    (subscription.clone(), self.touch_hub.clone(), operation_id.clone());
                Arc::new(move || {
                    subscription.cancel();
                    hub.unsubscribe(&operation_id);
                })
            };
            context.long_operations.insert(
                operation_id.clone(),
                LongOperationRecord {
                    operation_id: operation_id.clone(),
                    lease_id: lease.lease_id.clone(),
                    cancel,
                    retire: None,
                },
            );
            (operation_id, touches)
        };

        let next = {
            let (slot, subscription, operation_id, lease) =
                (self.me.clone(), subscription.clone(), operation_id.clone(), lease.clone());
            move || {
                let (slot, subscription, operation_id, lease) =
                    (slot.clone(), subscription.clone(), operation_id.clone(), lease.clone());
                async move {
                    let terminal = match subscription.next().await {
                        Ok(event) => return Ok(event),
                        Err(terminal) => terminal,
                    };
                    if let Some(slot) = slot.upgrade() {
                        slot.reconcile_active_screen_stream_terminal(&terminal, &operation_id, &lease);
                    }
                    Err(terminal)
                }
            }
        };
        let request_keyframe = {
            let subscription = subscription.clone();
            move || subscription.request_keyframe()
        };
        let set_rate = {
            let subscription = subscription.clone();
            move |rate| subscription.set_rate(rate)
        };
        // The touches end with the stream whatever state the Session is in: their reader (the
        // daemon's writer) waits on them until then.
        let close = {
            let (slot, hub, operation_id, lease) =
                (self.me.clone(), self.touch_hub.clone(), operation_id.clone(), lease.clone());
            move || {
                hub.unsubscribe(&operation_id);
                let (slot, operation_id, lease) = (slot.clone(), operation_id.clone(), lease.clone());
                async move {
                    if let Some(slot) = slot.upgrade() {
                        slot.close_long_operation(&operation_id, &lease);
                    }
                }
            }
        };
        Ok(ScreenStream::new(
            operation_id,
            self.device_id.clone(),
            output.token.session_id.clone(),
            output.token.ordinal,
            next,
            request_keyframe,
            close,
        )
        .with_codec(subscription.codec())
        .with_rate(set_rate)
        .with_touches(touches))
    }

    /// Starts recording the Session's screen into `request.directory` (an empty folder the video
    /// owns). The video is a long operation of the lease: releasing the lease stops it and closes
    /// its files. Retiring the Session ends it with the reason and, where the provider can, holds
    /// it open for the next Session (`ScreenVideo::termination`).
    pub(crate) async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
        lease: &LeaseIdentity,
    ) -> TrailResult<ScreenVideo> {
        let output = self.output_in::<dyn ScreenVideoConnection>(&self.lock(), lease, screen_video_unavailable)?;
        let continues = request.continuing.is_some();
        let recording = match output.output.start_screen_video(request).await {
            Ok(recording) => recording,
            Err(error) => return Err(self.handle_stream_failure(error, &output.token, &output.owner).await),
        };
        let timeline = recording.timeline();

        let registered = {
            let mut state = self.lock();
            // A video that continues keeps its timeline, which this device may still be writing to.
            if !state.video_timelines.iter().any(|known| Arc::ptr_eq(known, &timeline)) {
                state.video_timelines.push(timeline.clone());
            }
            match (state.phase, state.ready.as_mut()) {
                (Phase::Ready, Some(context))
                    if context.token == output.token && context.leases.contains_key(&lease.lease_id) =>
                {
                    let operation_id = self.make_id("video");
                    let ending = Arc::new(ScreenVideoEnding::new());
                    context.long_operations.insert(
                        operation_id.clone(),
                        video_operation(&operation_id, lease, &recording, &timeline, &ending),
                    );
                    Some((operation_id, ending))
                }
                _ => None,
            }
        };
        let Some((operation_id, ending)) = registered else {
            // The video it continues stays open for another try; a new one has nobody to go on
            // with it. The recording is settled even if the caller leaves meanwhile.
            let (recording, timeline) = (recording.clone(), timeline.clone());
            run_to_completion(async move {
                let continuation = if continues { continuation_of(recording.clone().suspend()).await } else { None };
                if continuation.is_none() {
                    finish_recording(recording.as_ref(), &timeline).await;
                }
            })
            .await;
            return Err(self.stale_session_error());
        };

        if let Some(unexpected_termination) = recording.unexpected_termination() {
            let (slot, recording, ending, operation_id, lease) =
                (self.me.clone(), recording.clone(), ending.clone(), operation_id.clone(), lease.clone());
            tokio::spawn(async move {
                let Some(error) = unexpected_termination.await else { return };
                let continuation = continuation_of(recording.suspend()).await;
                // Whoever goes on with the video releases this lease, and that must not close the
                // video.
                if let Some(slot) = slot.upgrade() {
                    slot.forget_long_operation(&operation_id, &lease);
                }
                ending.resolve(Some(ScreenVideoTermination { error, continuation }));
            });
        }

        let stop: ScreenVideoStop = {
            let (slot, operation_id, lease, recording, timeline, ending) = (
                self.me.clone(),
                operation_id.clone(),
                lease.clone(),
                recording.clone(),
                timeline.clone(),
                ending.clone(),
            );
            Arc::new(move || {
                let (slot, operation_id, lease, recording, timeline, ending) = (
                    slot.clone(),
                    operation_id.clone(),
                    lease.clone(),
                    recording.clone(),
                    timeline.clone(),
                    ending.clone(),
                );
                // Stopping runs to its end even if the caller leaves: the files are closed either way.
                Box::pin(run_to_completion(async move {
                    if let Some(slot) = slot.upgrade() {
                        slot.forget_long_operation(&operation_id, &lease);
                    }
                    let media = finish_recording(recording.as_ref(), &timeline).await;
                    ending.resolve(None);
                    media
                }))
            })
        };
        Ok(ScreenVideo {
            clip_id: operation_id,
            device_id: self.device_id.clone(),
            session_id: output.token.session_id.clone(),
            generation: output.token.ordinal,
            timeline,
            start_nanoseconds: recording.start_nanoseconds(),
            ending,
            stop_operation: stop,
        })
    }

    /// Drops a long operation's record without cancelling it: its owner finishes it.
    pub(super) fn forget_long_operation(&self, operation_id: &str, lease: &LeaseIdentity) {
        let mut state = self.lock();
        if state.phase != Phase::Ready {
            return;
        }
        let Some(context) = state.ready.as_mut() else { return };
        if context.token != lease.token
            || context.long_operations.get(operation_id).map(|operation| operation.lease_id.as_str())
                != Some(lease.lease_id.as_str())
        {
            return;
        }
        context.long_operations.remove(operation_id);
    }

    /// Reconciles only a terminal observed by a stream its lease still owns. Requiring the
    /// long-operation record fences a failure racing an explicit close or a lease release:
    /// whichever removed the ownership first wins.
    fn reconcile_active_screen_stream_terminal(
        &self,
        terminal: &ScreenStreamTerminal,
        operation_id: &str,
        lease: &LeaseIdentity,
    ) {
        let mut state = self.lock();
        if state.phase != Phase::Ready {
            return;
        }
        let Some(context) = state.ready.as_mut() else { return };
        if context.token != lease.token {
            return;
        }
        let Some(operation) = context.long_operations.get(operation_id) else { return };
        if operation.lease_id != lease.lease_id {
            return;
        }
        let Some(owner) = context.leases.get(&lease.lease_id).cloned() else { return };
        match terminal.disposition {
            ScreenStreamTerminalDisposition::ProducerFailure => {
                self.begin_retirement(
                    &mut state,
                    Retire::new(
                        terminal.error.clone(),
                        owner.owner.correlation_id.clone(),
                        terminal_reason(&terminal.error),
                    )
                    .triggered_by(&owner),
                );
            }
            ScreenStreamTerminalDisposition::SubscriberFailure => {
                let operation = context.long_operations.remove(operation_id);
                drop(state);
                if let Some(operation) = operation {
                    (operation.cancel)();
                }
            }
        }
    }

    fn close_long_operation(&self, operation_id: &str, lease: &LeaseIdentity) {
        let operation = {
            let mut state = self.lock();
            if state.phase != Phase::Ready {
                return;
            }
            let Some(context) = state.ready.as_mut() else { return };
            if context.token != lease.token
                || context.long_operations.get(operation_id).map(|operation| operation.lease_id.as_str())
                    != Some(lease.lease_id.as_str())
            {
                return;
            }
            context.long_operations.remove(operation_id)
        };
        if let Some(operation) = operation {
            (operation.cancel)();
        }
    }

    /// A stream or video could not be opened. A device that changed or went away retires the
    /// generation; the decision runs to its end even if the caller leaves.
    async fn handle_stream_failure(
        &self,
        error: TrailError,
        token: &GenerationToken,
        owner: &LeaseRecord,
    ) -> TrailError {
        if !matches!(
            error.code,
            TrailErrorCode::DeviceChanged
                | TrailErrorCode::DeviceNotFound
                | TrailErrorCode::DeviceNotReady
                | TrailErrorCode::SessionStale
        ) || !self.is_ready_on(token)
        {
            return error;
        }
        let (slot, reason, token, owner) = (self.arc(), error.clone(), token.clone(), owner.clone());
        run_to_completion(async move {
            // A cold capture start on a USB device can make the host switch the device's USB
            // configuration and drop the Session's sockets moments later; the adapter says so. The
            // Session still has to be rebuilt, but that is the expected path of the first open, not
            // an incident: it is written at debug level.
            let expected = slot.adapter.expects_transient_reconnect(&slot.device_id).await;
            let mut state = slot.lock();
            if state.phase != Phase::Ready || state.ready.as_ref().map(|context| &context.token) != Some(&token) {
                return;
            }
            let retire = Retire {
                expected,
                ..Retire::new(reason, owner.owner.correlation_id.clone(), RuntimeLifecycleTerminalReason::DeviceChanged)
                    .triggered_by(&owner)
            };
            slot.begin_retirement(&mut state, retire);
        })
        .await;
        error
    }

    fn is_ready_on(&self, token: &GenerationToken) -> bool {
        let state = self.lock();
        state.phase == Phase::Ready && state.ready.as_ref().map(|context| &context.token) == Some(token)
    }
}

/// The record of a recording: cancelled, it stops the recording; retired with the Session, it ends
/// the video with the reason and holds it open when the device stays to go on with it.
fn video_operation(
    operation_id: &str,
    lease: &LeaseIdentity,
    recording: &Arc<dyn PlatformScreenVideoRecording>,
    timeline: &Arc<ScreenVideoTimeline>,
    ending: &Arc<ScreenVideoEnding>,
) -> LongOperationRecord {
    // A Session going away still leaves readable files behind.
    let cancel = {
        let (recording, timeline, ending) = (recording.clone(), timeline.clone(), ending.clone());
        Arc::new(move || {
            let (recording, timeline, ending) = (recording.clone(), timeline.clone(), ending.clone());
            tokio::spawn(async move {
                finish_recording(recording.as_ref(), &timeline).await;
                ending.resolve(None);
            });
        })
    };
    let retire = {
        let (recording, timeline, ending) = (recording.clone(), timeline.clone(), ending.clone());
        Arc::new(move |reason: TrailError, terminal_reason: RuntimeLifecycleTerminalReason| {
            // Before the teardown starts: the stream it takes down is then no longer this
            // recording's.
            let suspension = terminal_reason.leaves_device_to_continue().then(|| recording.clone().suspend());
            let (recording, timeline, ending) = (recording.clone(), timeline.clone(), ending.clone());
            tokio::spawn(async move {
                let continuation = match suspension {
                    Some(suspension) => continuation_of(suspension).await,
                    None => None,
                };
                if continuation.is_none() {
                    finish_recording(recording.as_ref(), &timeline).await;
                }
                ending.resolve(Some(ScreenVideoTermination { error: reason, continuation }));
            });
        })
    };
    LongOperationRecord {
        operation_id: operation_id.to_owned(),
        lease_id: lease.lease_id.clone(),
        cancel,
        retire: Some(retire),
    }
}
