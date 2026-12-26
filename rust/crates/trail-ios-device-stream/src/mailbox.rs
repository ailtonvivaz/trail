//! The per-subscriber mailbox of the physical iPhone's encoded stream hot path.
//!
//! Producers never wait: every call only holds a short mutex. Backpressure discards stale encoded
//! work and requires a fresh decoder synchronization point.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamEpoch, ScreenStreamEvent,
    ScreenStreamLimits, ScreenStreamSaturating, ScreenStreamSubscriberStatistics, ScreenStreamTerminal,
};

static LOG: Logger = Logger::new(Area::Ios, "device-mirror");

type Delivery = Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>;

pub type IosDeviceKeyframeRequest = Arc<dyn Fn() + Send + Sync>;

/// The one pending `next` call.
enum Waiter {
    None,
    Waiting(Option<Waker>),
    /// Handed to the call, which has not collected it yet.
    Delivered(Box<Delivery>),
}

struct State {
    events: VecDeque<ScreenStreamEvent>,
    payload_bytes: usize,
    waiter: Waiter,
    cached_configuration: Option<EncodedScreenChunk>,
    awaiting_keyframe: bool,
    /// A configuration has left and its paired keyframe heads the queue: the consumer reads the
    /// two as one synchronization point, so no resynchronization may drop that keyframe.
    owes_keyframe: bool,
    cancelled: bool,
    terminal: Option<ScreenStreamTerminal>,
    dropped_frame_count: u64,
    resynchronization_count: u64,
    maximum_chunks: usize,
    maximum_bytes: usize,
}

/// What a mutation asks to happen once the lock is released.
#[derive(Default)]
struct Effects {
    wake: Option<Waker>,
    request_keyframe: bool,
}

pub struct IosDeviceBoundedScreenStreamMailbox {
    state: Mutex<State>,
    on_keyframe_request: IosDeviceKeyframeRequest,
}

impl IosDeviceBoundedScreenStreamMailbox {
    pub fn new(on_keyframe_request: IosDeviceKeyframeRequest) -> Self {
        Self::with(
            None,
            ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS,
            ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES,
            on_keyframe_request,
        )
    }

    pub fn with(
        cached_configuration: Option<EncodedScreenChunk>,
        maximum_chunks: usize,
        maximum_bytes: usize,
        on_keyframe_request: IosDeviceKeyframeRequest,
    ) -> Self {
        assert!(
            cached_configuration.as_ref().is_none_or(|chunk| chunk.kind == ScreenStreamChunkKind::Configuration),
            "The cached iOS device screen stream chunk must be codec configuration."
        );
        Self {
            state: Mutex::new(State {
                events: VecDeque::with_capacity(maximum_chunks.min(64)),
                payload_bytes: 0,
                waiter: Waiter::None,
                cached_configuration,
                awaiting_keyframe: false,
                owes_keyframe: false,
                cancelled: false,
                terminal: None,
                dropped_frame_count: 0,
                resynchronization_count: 0,
                maximum_chunks,
                maximum_bytes,
            }),
            on_keyframe_request,
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the queue and its byte count consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn offer(&self, event: ScreenStreamEvent) {
        let effects = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            match event {
                ScreenStreamEvent::Chunk(chunk) => match chunk.kind {
                    ScreenStreamChunkKind::Configuration => {
                        state.cached_configuration = Some(chunk);
                        state.begin_resynchronization(true)
                    }
                    ScreenStreamChunkKind::Keyframe => state.offer_keyframe(chunk),
                    ScreenStreamChunkKind::Delta => {
                        if state.awaiting_keyframe {
                            state.dropped_frame_count = ScreenStreamSaturating::increment(state.dropped_frame_count);
                            Effects::default()
                        } else {
                            state.offer_ordinary(ScreenStreamEvent::Chunk(chunk))
                        }
                    }
                },
                ScreenStreamEvent::Statistics(statistics) => {
                    state.offer_statistics(ScreenStreamEvent::Statistics(statistics))
                }
                // A physical iPhone has one display; no producer offers a companion panel.
                ScreenStreamEvent::Companion(_) => return,
            }
        };
        self.apply(effects);
    }

    pub fn request_keyframe(&self) {
        let effects = {
            let mut state = self.lock();
            if state.cancelled || state.awaiting_keyframe {
                return;
            }
            state.begin_resynchronization(true)
        };
        self.apply(effects);
    }

    /// Discards decoder state for a producer-known epoch transition without requesting once per
    /// subscriber. The hub follows this with one coalesced producer keyframe request.
    pub fn await_next_synchronization_point(&self) {
        let mut state = self.lock();
        if !state.cancelled {
            let _ = state.begin_resynchronization(false);
        }
    }

    /// Publishes configuration and its paired IDR as one bounded synchronization point without
    /// requesting another producer keyframe between the two sequence-bearing chunks.
    pub fn offer_synchronization_point(&self, configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) {
        assert!(configuration.kind == ScreenStreamChunkKind::Configuration);
        assert!(keyframe.kind == ScreenStreamChunkKind::Keyframe);
        let effects = {
            let mut state = self.lock();
            if state.cancelled {
                return;
            }
            state.offer_synchronization_point(configuration, keyframe)
        };
        self.apply(effects);
    }

    /// Whether this mailbox was offered the configuration of `epoch` (with its keyframe) and is
    /// not waiting for a resynchronization: a keyframe request would only discard what it holds.
    pub fn has_synchronization_point(&self, epoch: ScreenStreamEpoch) -> bool {
        let state = self.lock();
        !state.cancelled
            && !state.awaiting_keyframe
            && state.cached_configuration.as_ref().map(|chunk| chunk.epoch) == Some(epoch)
    }

    /// Whether this subscriber dropped its decoder state and waits for the next configuration and
    /// keyframe.
    pub fn is_awaiting_keyframe(&self) -> bool {
        let state = self.lock();
        !state.cancelled && state.awaiting_keyframe
    }

    pub fn statistics_snapshot(&self) -> ScreenStreamSubscriberStatistics {
        let state = self.lock();
        ScreenStreamSubscriberStatistics {
            dropped_frame_count: state.dropped_frame_count,
            resynchronization_count: state.resynchronization_count,
            buffered_chunk_count: state.events.len() as u64,
            buffered_byte_count: state.payload_bytes as u64,
            awaiting_keyframe_count: u64::from(state.awaiting_keyframe),
            ..Default::default()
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
            state.cancelled = true;
            state.terminal = terminal.clone();
            state.events.clear();
            state.payload_bytes = 0;
            state.awaiting_keyframe = false;
            state.cached_configuration = None;
            state.deliver(terminal.map_or(Ok(None), Err)).ok().flatten()
        };
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    fn apply(&self, effects: Effects) {
        if let Some(waker) = effects.wake {
            waker.wake();
        }
        if effects.request_keyframe {
            (self.on_keyframe_request)();
        }
    }

    fn poll_next(&self, registered: &mut bool, context: &mut Context<'_>) -> Poll<Delivery> {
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
        if let Some(event) = state.events.pop_front() {
            state.payload_bytes -= payload_bytes(&event);
            state.note_delivered(&event);
            return Poll::Ready(Ok(Some(event)));
        }
        if !matches!(state.waiter, Waiter::None) {
            return Poll::Ready(Err(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "An iOS device screen stream subscription supports one pending next call.",
            ))));
        }
        state.waiter = Waiter::Waiting(Some(context.waker().clone()));
        *registered = true;
        Poll::Pending
    }
}

/// Releases the waiter of an abandoned `next`, keeping an event it was handed.
struct PendingNext<'a> {
    mailbox: &'a IosDeviceBoundedScreenStreamMailbox,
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
            if let ScreenStreamEvent::Chunk(chunk) = &event {
                state.owes_keyframe = chunk.kind == ScreenStreamChunkKind::Keyframe;
            }
            state.payload_bytes += payload_bytes(&event);
            state.events.push_front(event);
        }
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for IosDeviceBoundedScreenStreamMailbox {
    async fn next(&self) -> Delivery {
        let mut pending = PendingNext { mailbox: self, registered: false };
        std::future::poll_fn(|context| self.poll_next(&mut pending.registered, context)).await
    }

    fn request_keyframe(&self) {
        IosDeviceBoundedScreenStreamMailbox::request_keyframe(self);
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

    /// Gives `event` to the waiting call.
    fn hand_over(&mut self, event: ScreenStreamEvent) -> Effects {
        self.note_delivered(&event);
        Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), request_keyframe: false }
    }

    fn offer_keyframe(&mut self, keyframe: EncodedScreenChunk) -> Effects {
        let configuration =
            self.cached_configuration.clone().filter(|configuration| configuration.epoch == keyframe.epoch);
        let Some(configuration) = configuration else {
            return self.terminate(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "An iOS device HEVC keyframe arrived without configuration for its epoch.",
            )));
        };
        if !self.awaiting_keyframe {
            return self.offer_ordinary(ScreenStreamEvent::Chunk(keyframe));
        }
        self.clear_queued_events(true);
        let events = [ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(keyframe)];
        if !self.can_append(&events) {
            return self.terminate(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS device decoder synchronization point exceeds mailbox bounds.",
            )));
        }
        self.awaiting_keyframe = false;
        self.resynchronization_count = ScreenStreamSaturating::increment(self.resynchronization_count);
        self.enqueue(events)
    }

    fn offer_synchronization_point(
        &mut self,
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk,
    ) -> Effects {
        self.cached_configuration = Some(configuration.clone());
        let events = [ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(keyframe)];
        if self.awaiting_keyframe {
            self.clear_queued_events(true);
        } else if !self.is_waiting() && !self.can_append(&events) {
            let _ = self.begin_resynchronization(false);
        }
        let completes_resynchronization = self.awaiting_keyframe;

        let fits = if self.is_waiting() { self.can_append(&events[1..]) } else { self.can_append(&events) };
        if !fits {
            return self.terminate(ScreenStreamTerminal::subscriber_failure(synchronization_point_overflow(&events)));
        }
        let effects = self.enqueue(events);
        self.awaiting_keyframe = false;
        if completes_resynchronization {
            self.resynchronization_count = ScreenStreamSaturating::increment(self.resynchronization_count);
        }
        effects
    }

    fn offer_ordinary(&mut self, event: ScreenStreamEvent) -> Effects {
        if self.is_waiting() {
            return self.hand_over(event);
        }
        if !self.can_append(std::slice::from_ref(&event)) {
            if matches!(event, ScreenStreamEvent::Chunk(_)) {
                self.dropped_frame_count = ScreenStreamSaturating::increment(self.dropped_frame_count);
            }
            return self.begin_resynchronization(true);
        }
        self.append(event);
        Effects::default()
    }

    fn offer_statistics(&mut self, event: ScreenStreamEvent) -> Effects {
        if self.is_waiting() && self.events.is_empty() {
            return Effects { wake: self.deliver(Ok(Some(event))).ok().flatten(), request_keyframe: false };
        }
        if let Some(queued) =
            self.events.iter_mut().rev().find(|queued| matches!(queued, ScreenStreamEvent::Statistics(_)))
        {
            *queued = event;
        } else if self.can_append(std::slice::from_ref(&event)) {
            self.append(event);
        }
        Effects::default()
    }

    /// Delivers the first of `events` to the waiting call, if any, and queues the rest.
    fn enqueue(&mut self, events: [ScreenStreamEvent; 2]) -> Effects {
        let mut effects = Effects::default();
        let mut events = events.into_iter();
        if self.is_waiting()
            && let Some(first) = events.next()
        {
            effects = self.hand_over(first);
        }
        for event in events {
            self.append(event);
        }
        effects
    }

    fn begin_resynchronization(&mut self, requests_producer: bool) -> Effects {
        self.clear_queued_events(true);
        if self.awaiting_keyframe {
            return Effects::default();
        }
        self.awaiting_keyframe = true;
        Effects { wake: None, request_keyframe: requests_producer }
    }

    fn terminate(&mut self, terminal: ScreenStreamTerminal) -> Effects {
        // Why a subscription ended is invisible to the client (it only sees the socket close).
        LOG.debug(
            "device screen stream subscription terminated",
            &[
                ("disposition", LogValue::public(terminal.disposition.as_str())),
                ("error.code", LogValue::public(terminal.error.code)),
                ("error", LogValue::private(&terminal.error.message)),
            ],
        );
        self.cancelled = true;
        self.terminal = Some(terminal.clone());
        self.clear_queued_events(false);
        self.awaiting_keyframe = false;
        self.owes_keyframe = false;
        self.cached_configuration = None;
        Effects { wake: self.deliver(Err(terminal)).ok().flatten(), request_keyframe: false }
    }

    /// Drops what is queued, but never the keyframe a delivered configuration is waiting for
    /// (`owes_keyframe`); a terminal (`record_drops` false) clears everything.
    fn clear_queued_events(&mut self, record_drops: bool) {
        let keeps = record_drops
            && self.owes_keyframe
            && matches!(
                self.events.front(),
                Some(ScreenStreamEvent::Chunk(chunk)) if chunk.kind == ScreenStreamChunkKind::Keyframe
            );
        let kept = if keeps { self.events.pop_front() } else { None };
        if record_drops {
            for event in &self.events {
                if matches!(event, ScreenStreamEvent::Chunk(_)) {
                    self.dropped_frame_count = ScreenStreamSaturating::increment(self.dropped_frame_count);
                }
            }
        }
        self.events.clear();
        self.payload_bytes = 0;
        if let Some(kept) = kept {
            self.append(kept);
        }
    }

    /// Tracks whether the consumer now holds a configuration whose keyframe is still queued.
    fn note_delivered(&mut self, event: &ScreenStreamEvent) {
        if let ScreenStreamEvent::Chunk(chunk) = event {
            self.owes_keyframe = chunk.kind == ScreenStreamChunkKind::Configuration;
        }
    }

    fn can_append(&self, events: &[ScreenStreamEvent]) -> bool {
        let added: usize = events.iter().map(payload_bytes).sum();
        self.events.len() + events.len() <= self.maximum_chunks
            && self.payload_bytes.checked_add(added).is_some_and(|total| total <= self.maximum_bytes)
    }

    fn append(&mut self, event: ScreenStreamEvent) {
        self.payload_bytes += payload_bytes(&event);
        self.events.push_back(event);
    }
}

fn payload_bytes(event: &ScreenStreamEvent) -> usize {
    match event {
        ScreenStreamEvent::Chunk(chunk) => chunk.payload.len(),
        ScreenStreamEvent::Statistics(_) | ScreenStreamEvent::Companion(_) => 0,
    }
}

fn synchronization_point_overflow(events: &[ScreenStreamEvent]) -> TrailError {
    let bytes: usize = events.iter().map(payload_bytes).sum();
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The iOS device decoder synchronization point exceeds mailbox bounds.",
    )
    .detail("bytes", bytes.to_string())
    .detail("maximumBytes", ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES.to_string())
}
