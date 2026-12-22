//! Per-subscriber non-suspending mailbox for the Android encoded stream hot path.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamEvent,
    ScreenStreamLimits, ScreenStreamSubscriberStatistics, ScreenStreamTerminal,
};

type Delivery = Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>;

struct QueuedEvent {
    event: ScreenStreamEvent,
    payload_bytes: usize,
}

struct State {
    events: VecDeque<QueuedEvent>,
    payload_bytes: usize,
    waiter: Option<oneshot::Sender<Delivery>>,
    cached_configuration: Option<EncodedScreenChunk>,
    awaiting_keyframe: bool,
    /// A configuration has left and its paired keyframe heads the queue: the consumer reads the two
    /// as one synchronization point, so no resynchronization may drop that keyframe.
    owes_keyframe: bool,
    cancelled: bool,
    terminal: Option<ScreenStreamTerminal>,
    dropped_frame_count: u64,
    resynchronization_count: u64,
    maximum_chunks: usize,
    maximum_bytes: usize,
}

/// What must happen outside the lock.
#[derive(Default)]
struct Effects {
    request_keyframe: bool,
}

pub struct AndroidBoundedScreenStreamMailbox {
    state: Mutex<State>,
    on_keyframe_request: Arc<dyn Fn() + Send + Sync>,
}

impl AndroidBoundedScreenStreamMailbox {
    pub fn new(
        maximum_chunks: usize,
        maximum_bytes: usize,
        on_keyframe_request: Arc<dyn Fn() + Send + Sync>,
    ) -> Self {
        Self::with_configuration(None, maximum_chunks, maximum_bytes, on_keyframe_request)
    }

    /// `cached_configuration`, when present, is codec configuration.
    pub fn with_configuration(
        cached_configuration: Option<EncodedScreenChunk>,
        maximum_chunks: usize,
        maximum_bytes: usize,
        on_keyframe_request: Arc<dyn Fn() + Send + Sync>,
    ) -> Self {
        debug_assert!(cached_configuration.as_ref().is_none_or(|c| c.kind == ScreenStreamChunkKind::Configuration));
        Self {
            state: Mutex::new(State {
                events: VecDeque::with_capacity(maximum_chunks.min(64)),
                payload_bytes: 0,
                waiter: None,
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

    pub fn with_default_limits(on_keyframe_request: Arc<dyn Fn() + Send + Sync>) -> Self {
        Self::new(
            ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS,
            ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES,
            on_keyframe_request,
        )
    }

    fn lock(&self) -> MutexGuard<'_, State> {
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
                            state.dropped_frame_count = state.dropped_frame_count.saturating_add(1);
                            Effects::default()
                        } else {
                            state.offer_ordinary(ScreenStreamEvent::Chunk(chunk))
                        }
                    }
                },
                statistics @ ScreenStreamEvent::Statistics(_) => state.offer_statistics(statistics),
                // Android devices light one display; no producer offers a companion panel.
                ScreenStreamEvent::Companion(_) => Effects::default(),
            }
        };
        if effects.request_keyframe {
            (self.on_keyframe_request)();
        }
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
        debug_assert_eq!(configuration.kind, ScreenStreamChunkKind::Configuration);
        debug_assert_eq!(keyframe.kind, ScreenStreamChunkKind::Keyframe);
        let mut state = self.lock();
        if !state.cancelled {
            state.offer_synchronization_point(configuration, keyframe);
        }
    }

    pub fn statistics_snapshot(&self) -> ScreenStreamSubscriberStatistics {
        let state = self.lock();
        ScreenStreamSubscriberStatistics {
            dropped_frame_count: state.dropped_frame_count,
            resynchronization_count: state.resynchronization_count,
            buffered_chunk_count: state.events.len() as u64,
            buffered_byte_count: state.payload_bytes as u64,
            awaiting_keyframe_count: u64::from(state.awaiting_keyframe),
            ..ScreenStreamSubscriberStatistics::default()
        }
    }

    /// Whether a consumer is parked in `next`; a seam for deterministic tests.
    #[cfg(test)]
    pub(crate) fn has_pending_consumer(&self) -> bool {
        self.lock().waiter.as_ref().is_some_and(|waiter| !waiter.is_closed())
    }

    pub fn finish(&self, terminal: Option<ScreenStreamTerminal>) {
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
        if let Some(waiter) = state.waiter.take() {
            // A consumer that stopped waiting has nothing to hear.
            let _ = waiter.send(terminal.map_or(Ok(None), Err));
        }
    }
}

/// Takes back an event a dropped `next` never read, so nothing is lost to cancellation.
struct PendingNext<'a> {
    mailbox: &'a AndroidBoundedScreenStreamMailbox,
    receiver: oneshot::Receiver<Delivery>,
    finished: bool,
}

impl Drop for PendingNext<'_> {
    fn drop(&mut self) {
        if self.finished {
            return;
        }
        let mut state = self.mailbox.lock();
        self.receiver.close();
        state.waiter = None;
        if let Ok(Ok(Some(event))) = self.receiver.try_recv()
            && !state.cancelled
        {
            let payload_bytes = payload_bytes(&event);
            state.payload_bytes += payload_bytes;
            state.events.push_front(QueuedEvent { event, payload_bytes });
        }
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for AndroidBoundedScreenStreamMailbox {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        let receiver = {
            let mut state = self.lock();
            if state.cancelled {
                return state.terminal.clone().map_or(Ok(None), Err);
            }
            if let Some(first) = state.events.pop_front() {
                state.payload_bytes -= first.payload_bytes;
                state.note_delivered(&first.event);
                return Ok(Some(first.event));
            }
            if state.has_waiter() {
                return Err(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "An Android screen stream subscription supports one pending next call.",
                )));
            }
            let (sender, receiver) = oneshot::channel();
            state.waiter = Some(sender);
            receiver
        };
        let mut pending = PendingNext { mailbox: self, receiver, finished: false };
        let delivery = (&mut pending.receiver).await;
        pending.finished = true;
        // The sender is dropped only with the mailbox, which `&self` keeps alive.
        delivery.unwrap_or(Ok(None))
    }

    fn request_keyframe(&self) {
        let effects = {
            let mut state = self.lock();
            if state.cancelled || state.awaiting_keyframe {
                return;
            }
            state.begin_resynchronization(true)
        };
        if effects.request_keyframe {
            (self.on_keyframe_request)();
        }
    }

    fn cancel(&self) {
        self.finish(None);
    }
}

fn payload_bytes(event: &ScreenStreamEvent) -> usize {
    match event {
        ScreenStreamEvent::Chunk(chunk) => chunk.payload.len(),
        _ => 0,
    }
}

impl State {
    fn has_waiter(&mut self) -> bool {
        if self.waiter.as_ref().is_some_and(oneshot::Sender::is_closed) {
            self.waiter = None;
        }
        self.waiter.is_some()
    }

    /// Hands `event` to the parked consumer. `Err` returns it when nobody waits.
    fn deliver(&mut self, event: ScreenStreamEvent) -> Result<(), ScreenStreamEvent> {
        if !self.has_waiter() {
            return Err(event);
        }
        let Some(waiter) = self.waiter.take() else { return Err(event) };
        self.note_delivered(&event);
        match waiter.send(Ok(Some(event))) {
            Ok(()) => Ok(()),
            Err(Ok(Some(event))) => Err(event),
            Err(_) => Ok(()),
        }
    }

    fn offer_keyframe(&mut self, keyframe: EncodedScreenChunk) -> Effects {
        let configuration = match &self.cached_configuration {
            Some(configuration) if configuration.epoch == keyframe.epoch => configuration.clone(),
            _ => {
                return self.terminate(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "An Android H.264 keyframe arrived without configuration for its epoch.",
                )));
            }
        };

        if self.awaiting_keyframe {
            self.clear_queued_events(true);
            let events = [ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(keyframe)];
            if !self.can_append(&events) {
                return self.terminate(ScreenStreamTerminal::subscriber_failure(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android decoder synchronization point exceeds mailbox bounds.",
                )));
            }
            self.awaiting_keyframe = false;
            self.resynchronization_count = self.resynchronization_count.saturating_add(1);
            return self.enqueue(events);
        }

        self.offer_ordinary(ScreenStreamEvent::Chunk(keyframe))
    }

    fn offer_synchronization_point(&mut self, configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) {
        self.cached_configuration = Some(configuration.clone());
        let events = [ScreenStreamEvent::Chunk(configuration), ScreenStreamEvent::Chunk(keyframe)];
        if self.awaiting_keyframe {
            self.clear_queued_events(true);
        } else if !self.has_waiter() && !self.can_append(&events) {
            let _ = self.begin_resynchronization(false);
        }
        let completes_resynchronization = self.awaiting_keyframe;

        let [first, second] = events;
        if self.has_waiter() {
            if !self.can_append(std::slice::from_ref(&second)) {
                let error = overflow_error(&[first, second]);
                self.terminate(ScreenStreamTerminal::subscriber_failure(error));
                return;
            }
            match self.deliver(first) {
                Ok(()) => self.append(second),
                Err(first) => {
                    self.append(first);
                    self.append(second);
                }
            }
        } else {
            let events = [first, second];
            if !self.can_append(&events) {
                let error = overflow_error(&events);
                self.terminate(ScreenStreamTerminal::subscriber_failure(error));
                return;
            }
            for event in events {
                self.append(event);
            }
        }
        self.awaiting_keyframe = false;
        if completes_resynchronization {
            self.resynchronization_count = self.resynchronization_count.saturating_add(1);
        }
    }

    fn offer_ordinary(&mut self, event: ScreenStreamEvent) -> Effects {
        let Err(event) = self.deliver(event) else { return Effects::default() };
        if !self.can_append(std::slice::from_ref(&event)) {
            if matches!(event, ScreenStreamEvent::Chunk(_)) {
                self.dropped_frame_count = self.dropped_frame_count.saturating_add(1);
            }
            return self.begin_resynchronization(true);
        }
        self.append(event);
        Effects::default()
    }

    fn offer_statistics(&mut self, mut event: ScreenStreamEvent) -> Effects {
        if self.events.is_empty() {
            match self.deliver(event) {
                Ok(()) => return Effects::default(),
                Err(returned) => event = returned,
            }
        }
        if let Some(queued) =
            self.events.iter_mut().rev().find(|queued| matches!(queued.event, ScreenStreamEvent::Statistics(_)))
        {
            *queued = QueuedEvent { event, payload_bytes: 0 };
            return Effects::default();
        }
        if self.can_append(std::slice::from_ref(&event)) {
            self.append(event);
        }
        Effects::default()
    }

    fn enqueue(&mut self, events: [ScreenStreamEvent; 2]) -> Effects {
        let [first, second] = events;
        match self.deliver(first) {
            Ok(()) => self.append(second),
            Err(first) => {
                self.append(first);
                self.append(second);
            }
        }
        Effects::default()
    }

    fn begin_resynchronization(&mut self, requests_producer: bool) -> Effects {
        self.clear_queued_events(true);
        if self.awaiting_keyframe {
            return Effects::default();
        }
        self.awaiting_keyframe = true;
        Effects { request_keyframe: requests_producer }
    }

    fn terminate(&mut self, terminal: ScreenStreamTerminal) -> Effects {
        self.cancelled = true;
        self.terminal = Some(terminal.clone());
        self.clear_queued_events(false);
        self.awaiting_keyframe = false;
        self.owes_keyframe = false;
        self.cached_configuration = None;
        if let Some(waiter) = self.waiter.take() {
            // A consumer that stopped waiting reads the terminal on its next call.
            let _ = waiter.send(Err(terminal));
        }
        Effects::default()
    }

    /// Drops what is queued, but never the keyframe a delivered configuration is waiting for
    /// (`owes_keyframe`); a terminal clears everything.
    fn clear_queued_events(&mut self, record_drops: bool) {
        let keep_first = record_drops
            && self.owes_keyframe
            && self.events.front().is_some_and(|queued| {
                matches!(&queued.event, ScreenStreamEvent::Chunk(chunk) if chunk.kind == ScreenStreamChunkKind::Keyframe)
            });
        let kept = if keep_first { self.events.pop_front() } else { None };
        if record_drops {
            let dropped =
                self.events.iter().filter(|queued| matches!(queued.event, ScreenStreamEvent::Chunk(_))).count();
            self.dropped_frame_count = self.dropped_frame_count.saturating_add(dropped as u64);
        }
        self.events.clear();
        self.payload_bytes = 0;
        if let Some(kept) = kept {
            self.append(kept.event);
        }
    }

    /// Tracks whether the consumer now holds a configuration whose keyframe is still queued.
    fn note_delivered(&mut self, event: &ScreenStreamEvent) {
        if let ScreenStreamEvent::Chunk(chunk) = event {
            self.owes_keyframe = chunk.kind == ScreenStreamChunkKind::Configuration;
        }
    }

    fn can_append(&self, events: &[ScreenStreamEvent]) -> bool {
        if self.events.len() + events.len() > self.maximum_chunks {
            return false;
        }
        let additional: usize = events.iter().map(payload_bytes).sum();
        additional <= self.maximum_bytes.saturating_sub(self.payload_bytes)
    }

    fn append(&mut self, event: ScreenStreamEvent) {
        let bytes = payload_bytes(&event);
        self.events.push_back(QueuedEvent { event, payload_bytes: bytes });
        self.payload_bytes += bytes;
    }
}

fn overflow_error(events: &[ScreenStreamEvent]) -> TrailError {
    let bytes: usize = events.iter().map(payload_bytes).sum();
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android decoder synchronization point exceeds mailbox bounds.",
    )
    .detail("bytes", bytes.to_string())
    .detail("maximumBytes", ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES.to_string())
}
