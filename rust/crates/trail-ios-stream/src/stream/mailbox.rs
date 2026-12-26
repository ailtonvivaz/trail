//! A single-subscriber mailbox for the encoded screen hot path.
//!
//! Producers never wait: `offer`, `request_keyframe` and `cancel` only hold a short mutex.
//! Backpressure discards stale encoded work and requires a fresh decoder synchronization point.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};

use async_trait::async_trait;
use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind,
    ScreenStreamDurationHistogramAccumulator, ScreenStreamEvent, ScreenStreamLimits, ScreenStreamSaturating,
    ScreenStreamSubscriberStatistics, ScreenStreamTerminal,
};

type Delivery = Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>;

pub type KeyframeRequest = Arc<dyn Fn() + Send + Sync>;

#[derive(Debug, Clone, Copy)]
pub struct MailboxMetricsDiagnostics {
    pub statistics: ScreenStreamSubscriberStatistics,
    pub maximum_buffered_chunk_count: u64,
    pub maximum_buffered_byte_count: u64,
}

struct QueuedEvent {
    event: ScreenStreamEvent,
    queued_at: u64,
}

/// The one pending `next` call.
enum Waiter {
    None,
    Waiting(Option<Waker>),
    /// Handed to the call, which has not collected it yet.
    Delivered(Box<Delivery>),
}

struct State {
    events: VecDeque<QueuedEvent>,
    queued_payload_bytes: usize,
    waiter: Waiter,
    cached_configuration: Option<EncodedScreenChunk>,
    awaiting_keyframe: bool,
    /// The companion panel's sequence: its own configuration and keyframe gate. Companion chunks
    /// are best effort; losing one never resynchronizes the main sequence.
    companion_configuration: Option<EncodedScreenChunk>,
    companion_awaiting_keyframe: bool,
    cancelled: bool,
    terminal: Option<ScreenStreamTerminal>,
    created_at: u64,
    first_synchronization_point_recorded: bool,
    dropped_frame_count: u64,
    resynchronization_count: u64,
    maximum_buffered_chunk_count: u64,
    maximum_buffered_byte_count: u64,
    queue_nanoseconds: ScreenStreamDurationHistogramAccumulator,
    first_synchronization_point_nanoseconds: ScreenStreamDurationHistogramAccumulator,
}

/// What a mutation asks to happen once the lock is released.
#[derive(Default)]
struct Effects {
    wake: Option<Waker>,
    request_keyframe: bool,
    request_companion_keyframe: bool,
}

pub struct BoundedScreenStreamMailbox {
    state: Mutex<State>,
    on_keyframe_request: KeyframeRequest,
    on_companion_keyframe_request: KeyframeRequest,
    clock: SharedClock,
}

impl BoundedScreenStreamMailbox {
    pub fn new(on_keyframe_request: impl Fn() + Send + Sync + 'static) -> Self {
        Self::with(None, ContinuousRuntimeClock::shared(), Arc::new(on_keyframe_request), Arc::new(|| {}))
    }

    pub fn with(
        cached_configuration: Option<EncodedScreenChunk>,
        clock: SharedClock,
        on_keyframe_request: KeyframeRequest,
        on_companion_keyframe_request: KeyframeRequest,
    ) -> Self {
        assert!(
            cached_configuration.as_ref().is_none_or(|chunk| chunk.kind == ScreenStreamChunkKind::Configuration),
            "The cached screen stream chunk must be codec configuration."
        );
        let created_at = clock.now();
        Self {
            state: Mutex::new(State {
                events: VecDeque::with_capacity(ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS),
                queued_payload_bytes: 0,
                waiter: Waiter::None,
                cached_configuration,
                awaiting_keyframe: false,
                companion_configuration: None,
                companion_awaiting_keyframe: true,
                cancelled: false,
                terminal: None,
                created_at,
                first_synchronization_point_recorded: false,
                dropped_frame_count: 0,
                resynchronization_count: 0,
                maximum_buffered_chunk_count: 0,
                maximum_buffered_byte_count: 0,
                queue_nanoseconds: ScreenStreamDurationHistogramAccumulator::new(),
                first_synchronization_point_nanoseconds: ScreenStreamDurationHistogramAccumulator::new(),
            }),
            on_keyframe_request,
            on_companion_keyframe_request,
            clock,
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the queue and its byte count consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn offer(&self, event: ScreenStreamEvent) {
        let now = self.clock.now();
        let effects = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            match event {
                ScreenStreamEvent::Chunk(chunk) => match chunk.kind {
                    ScreenStreamChunkKind::Configuration => {
                        state.cached_configuration = Some(chunk);
                        state.begin_resynchronization(0)
                    }
                    ScreenStreamChunkKind::Keyframe => state.offer_keyframe(chunk, now),
                    ScreenStreamChunkKind::Delta => {
                        if state.awaiting_keyframe {
                            state.dropped_frame_count = ScreenStreamSaturating::increment(state.dropped_frame_count);
                            Effects::default()
                        } else {
                            state.offer_ordinary(ScreenStreamEvent::Chunk(chunk), now)
                        }
                    }
                },
                ScreenStreamEvent::Statistics(statistics) => {
                    state.offer_statistics(ScreenStreamEvent::Statistics(statistics), now)
                }
                ScreenStreamEvent::Companion(chunk) => state.offer_companion(chunk, now),
            }
        };
        self.apply(effects);
    }

    pub fn request_keyframe(&self) {
        let effects = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            // Already waiting (for example, after a geometry change that expects the producer's
            // next IDR): a static screen produces no next frame, so the subscriber's explicit
            // request still reaches the producer, which coalesces captures.
            if state.awaiting_keyframe {
                Effects { request_keyframe: true, ..Effects::default() }
            } else {
                state.begin_resynchronization(0)
            }
        };
        self.apply(effects);
    }

    /// Drops stale decoder work when the producer already has a forced IDR in hand (for example,
    /// the first frame of a new resolution epoch). Unlike `request_keyframe`, this does not ask
    /// the shared source for another capture.
    pub fn await_next_synchronization_point(&self) {
        let mut state = self.lock();
        if !state.cancelled {
            let _ = state.begin_resynchronization(0);
        }
    }

    /// Publishes the codec configuration and its paired IDR atomically, avoiding a redundant
    /// keyframe request between the two chunks.
    pub fn offer_synchronization_point(&self, configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) {
        assert!(configuration.kind == ScreenStreamChunkKind::Configuration);
        assert!(keyframe.kind == ScreenStreamChunkKind::Keyframe);
        let now = self.clock.now();
        let effects = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            state.offer_synchronization_point(configuration, keyframe, now)
        };
        // The pair's own keyframe is in hand: only a dropped companion asks for another.
        self.apply(effects);
    }

    fn apply(&self, effects: Effects) {
        if let Some(waker) = effects.wake {
            waker.wake();
        }
        if effects.request_keyframe {
            (self.on_keyframe_request)();
        }
        if effects.request_companion_keyframe {
            (self.on_companion_keyframe_request)();
        }
    }

    pub fn statistics_snapshot(&self) -> ScreenStreamSubscriberStatistics {
        self.metrics_diagnostics().statistics
    }

    pub fn metrics_diagnostics(&self) -> MailboxMetricsDiagnostics {
        let state = self.lock();
        MailboxMetricsDiagnostics {
            statistics: ScreenStreamSubscriberStatistics {
                dropped_frame_count: state.dropped_frame_count,
                resynchronization_count: state.resynchronization_count,
                buffered_chunk_count: state.events.len() as u64,
                buffered_byte_count: state.queued_payload_bytes as u64,
                awaiting_keyframe_count: u64::from(state.awaiting_keyframe),
                queue_nanoseconds: state.queue_nanoseconds.snapshot(),
                first_synchronization_point_nanoseconds: state.first_synchronization_point_nanoseconds.snapshot(),
            },
            maximum_buffered_chunk_count: state.maximum_buffered_chunk_count,
            maximum_buffered_byte_count: state.maximum_buffered_byte_count,
        }
    }

    pub fn finish(&self, terminal: ScreenStreamTerminal) {
        self.finish_with(Some(terminal));
    }

    fn finish_with(&self, terminal: Option<ScreenStreamTerminal>) {
        let waker = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            let delivery = terminal.clone().map_or(Ok(None), Err);
            state.close(terminal);
            state.deliver(delivery).ok()
        };
        if let Some(Some(waker)) = waker {
            waker.wake();
        }
    }

    fn poll_next(&self, registered: &mut bool, now: u64, context: &mut Context<'_>) -> Poll<Delivery> {
        let mut state = self.lock();
        if *registered {
            return match std::mem::replace(&mut state.waiter, Waiter::None) {
                Waiter::Delivered(delivery) => {
                    *registered = false;
                    Poll::Ready(*delivery)
                }
                _ => {
                    state.waiter = Waiter::Waiting(Some(context.waker().clone()));
                    Poll::Pending
                }
            };
        }
        if state.cancelled {
            return Poll::Ready(state.terminal.clone().map_or(Ok(None), Err));
        }
        if let Some(event) = state.pop_first(now) {
            return Poll::Ready(Ok(Some(event)));
        }
        if !matches!(state.waiter, Waiter::None) {
            return Poll::Ready(Err(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "A screen stream subscription supports only one pending next call.",
            ))));
        }
        state.waiter = Waiter::Waiting(Some(context.waker().clone()));
        *registered = true;
        Poll::Pending
    }
}

/// Releases the waiter of an abandoned `next`, keeping an event it was handed.
struct PendingNext<'a> {
    mailbox: &'a BoundedScreenStreamMailbox,
    registered: bool,
}

impl Drop for PendingNext<'_> {
    fn drop(&mut self) {
        if !self.registered {
            return;
        }
        let mut state = self.mailbox.lock();
        if let Waiter::Delivered(delivery) = std::mem::replace(&mut state.waiter, Waiter::None)
            && let Ok(Some(event)) = *delivery
            && !state.cancelled
        {
            state.queued_payload_bytes += payload_bytes(&event);
            let queued_at = self.mailbox.clock.now();
            state.events.push_front(QueuedEvent { event, queued_at });
        }
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for BoundedScreenStreamMailbox {
    async fn next(&self) -> Delivery {
        let now = self.clock.now();
        let mut pending = PendingNext { mailbox: self, registered: false };
        std::future::poll_fn(|context| self.poll_next(&mut pending.registered, now, context)).await
    }

    fn request_keyframe(&self) {
        BoundedScreenStreamMailbox::request_keyframe(self);
    }

    fn cancel(&self) {
        self.finish_with(None);
    }
}

impl State {
    /// Hands `delivery` to the waiting call; gives it back when none waits.
    // The error hands the delivery back to its sender by value, without allocating.
    #[allow(clippy::result_large_err)]
    fn deliver(&mut self, delivery: Delivery) -> Result<Option<Waker>, Delivery> {
        match &mut self.waiter {
            Waiter::Waiting(waker) => {
                let waker = waker.take();
                self.waiter = Waiter::Delivered(Box::new(delivery));
                Ok(waker)
            }
            _ => Err(delivery),
        }
    }

    fn is_waiting(&self) -> bool {
        matches!(self.waiter, Waiter::Waiting(_))
    }

    fn close(&mut self, terminal: Option<ScreenStreamTerminal>) {
        self.cancelled = true;
        self.terminal = terminal;
        self.events.clear();
        self.queued_payload_bytes = 0;
        self.awaiting_keyframe = false;
        self.cached_configuration = None;
    }

    fn terminate(&mut self, terminal: ScreenStreamTerminal) -> Effects {
        if self.cancelled {
            return Effects::default();
        }
        self.close(Some(terminal.clone()));
        Effects { wake: self.deliver(Err(terminal)).ok().flatten(), ..Effects::default() }
    }

    fn offer_keyframe(&mut self, keyframe: EncodedScreenChunk, now: u64) -> Effects {
        let epoch = keyframe.epoch;
        if self.cached_configuration.as_ref().map(|chunk| chunk.epoch) != Some(epoch) {
            return self.terminate(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "An H.264 keyframe arrived without decoder configuration for its epoch.",
            )));
        }
        let event = ScreenStreamEvent::Chunk(keyframe);
        if !self.awaiting_keyframe {
            if self.is_waiting() {
                self.record_first_synchronization_point(now);
                return Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), ..Effects::default() };
            }
            if self.can_append(std::slice::from_ref(&event)) {
                self.append(event, now);
                self.record_first_synchronization_point(now);
                return Effects::default();
            }
            let _ = self.begin_resynchronization(0);
        } else {
            self.clear_queued_events(true);
        }
        let mut point = Vec::with_capacity(2);
        if let Some(configuration) = self.cached_configuration.as_ref().filter(|chunk| chunk.epoch == epoch) {
            point.push(ScreenStreamEvent::Chunk(configuration.clone()));
        }
        point.push(event);
        self.publish(point, now)
    }

    /// Every subscriber receives both sequence-bearing chunks. Sending only the IDR to an already
    /// synchronized subscriber would create an apparent wire gap because the shared producer has
    /// already assigned a sequence to the configuration chunk.
    fn offer_synchronization_point(
        &mut self,
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk,
        now: u64,
    ) -> Effects {
        self.cached_configuration = Some(configuration.clone());
        let point = vec![ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(keyframe)];
        if self.awaiting_keyframe {
            self.clear_queued_events(true);
        } else if !self.is_waiting() && !self.can_append(&point) {
            // What this asks for is not forwarded: the pair about to go out is the keyframe.
            let _ = self.begin_resynchronization(0);
        }
        self.publish(point, now)
    }

    /// Delivers a decoder synchronization point, whole or not at all.
    fn publish(&mut self, mut point: Vec<ScreenStreamEvent>, now: u64) -> Effects {
        let fits = if self.is_waiting() { self.can_append(&point[1..]) } else { self.can_append(&point) };
        if !fits {
            return self.terminate(ScreenStreamTerminal::subscriber_failure(synchronization_point_overflow(&point)));
        }
        let mut effects = Effects::default();
        if self.is_waiting() {
            let first = point.remove(0);
            effects.wake = self.deliver(Ok(Some(first))).ok().flatten();
        }
        for event in point {
            self.append(event, now);
        }
        self.awaiting_keyframe = false;
        self.record_first_synchronization_point(now);
        effects
    }

    fn offer_ordinary(&mut self, event: ScreenStreamEvent, now: u64) -> Effects {
        if self.is_waiting() {
            return Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), ..Effects::default() };
        }
        if !self.can_append(std::slice::from_ref(&event)) {
            return self.begin_resynchronization(dropped_frames(&event));
        }
        self.append(event, now);
        Effects::default()
    }

    /// A companion configuration waits for its keyframe; the pair goes out together, and deltas
    /// only after it. Without room the companion waits for its next keyframe; the main sequence
    /// is never touched.
    fn offer_companion(&mut self, chunk: EncodedScreenChunk, now: u64) -> Effects {
        let ask_again = || Effects { request_companion_keyframe: true, ..Effects::default() };
        match chunk.kind {
            ScreenStreamChunkKind::Configuration => {
                self.companion_configuration = Some(chunk);
                self.companion_awaiting_keyframe = true;
                Effects::default()
            }
            ScreenStreamChunkKind::Keyframe => {
                let Some(configuration) = self.companion_configuration.clone() else {
                    return ask_again();
                };
                let mut events = vec![ScreenStreamEvent::Companion(configuration), ScreenStreamEvent::Companion(chunk)];
                let mut wake = None;
                if self.is_waiting() {
                    wake = self.deliver(Ok(Some(events.remove(0)))).ok().flatten();
                }
                if !self.can_append(&events) {
                    self.companion_awaiting_keyframe = true;
                    return Effects { wake, request_companion_keyframe: true, ..Effects::default() };
                }
                for event in events {
                    self.append(event, now);
                }
                self.companion_awaiting_keyframe = false;
                Effects { wake, ..Effects::default() }
            }
            ScreenStreamChunkKind::Delta => {
                if self.companion_awaiting_keyframe {
                    return Effects::default();
                }
                let event = ScreenStreamEvent::Companion(chunk);
                if self.is_waiting() {
                    return Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), ..Effects::default() };
                }
                if !self.can_append(std::slice::from_ref(&event)) {
                    self.companion_awaiting_keyframe = true;
                    return ask_again();
                }
                self.append(event, now);
                Effects::default()
            }
        }
    }

    fn offer_statistics(&mut self, event: ScreenStreamEvent, now: u64) -> Effects {
        if self.is_waiting() {
            return Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), ..Effects::default() };
        }
        if let Some(queued) =
            self.events.iter_mut().rev().find(|queued| matches!(queued.event, ScreenStreamEvent::Statistics(_)))
        {
            *queued = QueuedEvent { event, queued_at: now };
        } else if self.can_append(std::slice::from_ref(&event)) {
            self.append(event, now);
        }
        Effects::default()
    }

    fn begin_resynchronization(&mut self, additionally_dropped: u64) -> Effects {
        let dropped = ScreenStreamSaturating::add(self.queued_dropped_frames(), additionally_dropped);
        self.dropped_frame_count = ScreenStreamSaturating::add(self.dropped_frame_count, dropped);
        let dropped_companion =
            self.events.iter().any(|queued| matches!(queued.event, ScreenStreamEvent::Companion(_)));
        self.clear_queued_events(false);
        if dropped_companion {
            self.companion_awaiting_keyframe = true;
        }
        if self.awaiting_keyframe {
            return Effects { request_companion_keyframe: dropped_companion, ..Effects::default() };
        }
        self.awaiting_keyframe = true;
        if self.first_synchronization_point_recorded {
            self.resynchronization_count = ScreenStreamSaturating::increment(self.resynchronization_count);
        }
        Effects { wake: None, request_keyframe: true, request_companion_keyframe: dropped_companion }
    }

    fn can_append(&self, events: &[ScreenStreamEvent]) -> bool {
        if self.events.len() + events.len() > ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS {
            return false;
        }
        let added: usize = events.iter().map(payload_bytes).sum();
        self.queued_payload_bytes
            .checked_add(added)
            .is_some_and(|total| total <= ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES)
    }

    fn append(&mut self, event: ScreenStreamEvent, queued_at: u64) {
        self.queued_payload_bytes += payload_bytes(&event);
        self.events.push_back(QueuedEvent { event, queued_at });
        self.maximum_buffered_chunk_count = self.maximum_buffered_chunk_count.max(self.events.len() as u64);
        self.maximum_buffered_byte_count = self.maximum_buffered_byte_count.max(self.queued_payload_bytes as u64);
    }

    fn pop_first(&mut self, now: u64) -> Option<ScreenStreamEvent> {
        let queued = self.events.pop_front()?;
        self.queued_payload_bytes -= payload_bytes(&queued.event);
        if let Some(elapsed) = now.checked_sub(queued.queued_at) {
            self.queue_nanoseconds.record(elapsed);
        }
        Some(queued.event)
    }

    fn queued_dropped_frames(&self) -> u64 {
        self.events.iter().fold(0, |count, queued| ScreenStreamSaturating::add(count, dropped_frames(&queued.event)))
    }

    fn clear_queued_events(&mut self, record_drops: bool) {
        if record_drops {
            self.dropped_frame_count =
                ScreenStreamSaturating::add(self.dropped_frame_count, self.queued_dropped_frames());
        }
        self.events.clear();
        self.queued_payload_bytes = 0;
    }

    fn record_first_synchronization_point(&mut self, now: u64) {
        if self.first_synchronization_point_recorded {
            return;
        }
        self.first_synchronization_point_recorded = true;
        if let Some(elapsed) = now.checked_sub(self.created_at) {
            self.first_synchronization_point_nanoseconds.record(elapsed);
        }
    }
}

fn payload_bytes(event: &ScreenStreamEvent) -> usize {
    match event {
        ScreenStreamEvent::Chunk(chunk) | ScreenStreamEvent::Companion(chunk) => chunk.payload.len(),
        ScreenStreamEvent::Statistics(_) => 0,
    }
}

fn dropped_frames(event: &ScreenStreamEvent) -> u64 {
    match event {
        ScreenStreamEvent::Chunk(chunk) if chunk.kind != ScreenStreamChunkKind::Configuration => 1,
        _ => 0,
    }
}

fn synchronization_point_overflow(events: &[ScreenStreamEvent]) -> TrailError {
    let bytes: usize = events
        .iter()
        .map(|event| match event {
            ScreenStreamEvent::Chunk(chunk) => chunk.payload.len(),
            _ => 0,
        })
        .sum();
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "An H.264 decoder synchronization point exceeds the bounded subscriber mailbox.",
    )
    .detail("bytes", bytes.to_string())
    .detail("maximumBytes", ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES.to_string())
}
