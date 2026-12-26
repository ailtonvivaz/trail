//! The bounded handoff between a screen stream's control and media readers and its one writer.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard, PoisonError};

use tokio::sync::oneshot;
use trail_base::SharedClock;

const DURATION_HISTOGRAM_UPPER_BOUNDS: [u64; 15] = [
    1_000_000,
    2_000_000,
    4_000_000,
    8_000_000,
    16_000_000,
    33_000_000,
    50_000_000,
    100_000_000,
    150_000_000,
    250_000_000,
    500_000_000,
    1_000_000_000,
    3_000_000_000,
    10_000_000_000,
    u64::MAX,
];

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonScreenStreamDurationHistogramSnapshot {
    pub sample_count: u64,
    pub total_nanoseconds: u64,
    pub maximum_nanoseconds: u64,
    pub cumulative_bucket_counts: Vec<u64>,
}

impl DaemonScreenStreamDurationHistogramSnapshot {
    /// A histogram with no sample.
    pub fn empty() -> Self {
        Self {
            sample_count: 0,
            total_nanoseconds: 0,
            maximum_nanoseconds: 0,
            cumulative_bucket_counts: vec![0; DURATION_HISTOGRAM_UPPER_BOUNDS.len()],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonScreenStreamTransportStatisticsSnapshot {
    pub written_media_count: u64,
    pub written_media_byte_count: u64,
    pub buffered_element_count: u64,
    pub buffered_byte_count: u64,
    pub write_in_flight_count: u64,
    pub pending_send_count: u64,
    pub active_stream_task_count: u64,
    pub queue_nanoseconds: DaemonScreenStreamDurationHistogramSnapshot,
    pub write_nanoseconds: DaemonScreenStreamDurationHistogramSnapshot,
}

impl DaemonScreenStreamTransportStatisticsSnapshot {
    /// A transport that has written nothing and holds nothing.
    pub fn empty() -> Self {
        Self {
            written_media_count: 0,
            written_media_byte_count: 0,
            buffered_element_count: 0,
            buffered_byte_count: 0,
            write_in_flight_count: 0,
            pending_send_count: 0,
            active_stream_task_count: 0,
            queue_nanoseconds: DaemonScreenStreamDurationHistogramSnapshot::empty(),
            write_nanoseconds: DaemonScreenStreamDurationHistogramSnapshot::empty(),
        }
    }
}

struct BufferedElement<Element> {
    element: Element,
    enqueued_at_monotonic_nanoseconds: u64,
    byte_count: usize,
    media_count: usize,
}

/// A producer parked for room. `element_bytes` lets the mailbox wake only a waiter that can
/// actually proceed: an element above `maximum_buffered_bytes` never fits the buffer, so it is
/// woken only when the writer parks in `next()` and can take it directly.
struct CapacityWaiter {
    id: u64,
    wake: oneshot::Sender<bool>,
    element_bytes: usize,
}

#[derive(Default)]
struct DurationHistogram {
    sample_count: u64,
    total_nanoseconds: u64,
    maximum_nanoseconds: u64,
    cumulative_bucket_counts: [u64; DURATION_HISTOGRAM_UPPER_BOUNDS.len()],
}

impl DurationHistogram {
    fn record(&mut self, duration: u64) {
        self.sample_count = self.sample_count.wrapping_add(1);
        self.total_nanoseconds = self.total_nanoseconds.saturating_add(duration);
        self.maximum_nanoseconds = self.maximum_nanoseconds.max(duration);
        for (count, upper_bound) in self.cumulative_bucket_counts.iter_mut().zip(DURATION_HISTOGRAM_UPPER_BOUNDS) {
            if duration <= upper_bound {
                *count = count.wrapping_add(1);
            }
        }
    }

    fn snapshot(&self) -> DaemonScreenStreamDurationHistogramSnapshot {
        DaemonScreenStreamDurationHistogramSnapshot {
            sample_count: self.sample_count,
            total_nanoseconds: self.total_nanoseconds,
            maximum_nanoseconds: self.maximum_nanoseconds,
            cumulative_bucket_counts: self.cumulative_bucket_counts.to_vec(),
        }
    }
}

struct MailboxState<Element> {
    buffered: VecDeque<BufferedElement<Element>>,
    buffered_bytes: usize,
    receiver: Option<(u64, oneshot::Sender<Option<Element>>)>,
    drain_waiters: Vec<oneshot::Sender<()>>,
    capacity_waiters: VecDeque<CapacityWaiter>,
    next_waiter_id: u64,
    finishing: bool,
    writer_has_in_flight_element: bool,
    in_flight_started_at_monotonic_nanoseconds: Option<u64>,
    in_flight_byte_count: usize,
    in_flight_media_count: usize,
    written_media_count: u64,
    written_media_byte_count: u64,
    active_stream_task_count: u64,
    queue_nanoseconds: DurationHistogram,
    write_nanoseconds: DurationHistogram,
}

type Measure<Element> = Box<dyn Fn(&Element) -> usize + Send + Sync>;

/// A bounded handoff between the control and media readers and the one WebSocket writer. A
/// producer that finds the bound full waits for the writer to take an element (backpressure: a
/// device that hands frames over in bursts, as a physical iPhone over its tunnel does, must not
/// cost the connection). Waiters are bounded by `maximum_waiting_senders` (one per producer task);
/// one more is refused, and finishing or aborting refuses every waiter, so the transport can close
/// the connection. Messages are never kept in an unbounded queue.
pub struct DaemonScreenStreamOutboundMailbox<Element> {
    capacity: usize,
    maximum_buffered_bytes: usize,
    maximum_element_bytes: usize,
    byte_count: Measure<Element>,
    media_count: Measure<Element>,
    maximum_waiting_senders: usize,
    clock: SharedClock,
    state: Mutex<MailboxState<Element>>,
}

impl<Element: Send> DaemonScreenStreamOutboundMailbox<Element> {
    pub const DEFAULT_MAXIMUM_WAITING_SENDERS: usize = 4;

    /// A mailbox of at most `capacity` elements and `maximum_buffered_bytes` bytes. An element up
    /// to `maximum_element_bytes` (at least the buffer's bound) is still accepted: it waits for the
    /// writer and goes straight to it.
    pub fn new(
        capacity: usize,
        maximum_buffered_bytes: usize,
        maximum_element_bytes: Option<usize>,
        byte_count: impl Fn(&Element) -> usize + Send + Sync + 'static,
        media_count: impl Fn(&Element) -> usize + Send + Sync + 'static,
        maximum_waiting_senders: usize,
        clock: SharedClock,
    ) -> Self {
        let capacity = capacity.max(1);
        let maximum_buffered_bytes = maximum_buffered_bytes.max(1);
        let maximum_element_bytes = maximum_element_bytes.unwrap_or(maximum_buffered_bytes).max(maximum_buffered_bytes);
        Self {
            capacity,
            maximum_buffered_bytes,
            maximum_element_bytes,
            byte_count: Box::new(byte_count),
            media_count: Box::new(media_count),
            maximum_waiting_senders,
            clock,
            state: Mutex::new(MailboxState {
                buffered: VecDeque::with_capacity(capacity),
                buffered_bytes: 0,
                receiver: None,
                drain_waiters: Vec::new(),
                capacity_waiters: VecDeque::new(),
                next_waiter_id: 0,
                finishing: false,
                writer_has_in_flight_element: false,
                in_flight_started_at_monotonic_nanoseconds: None,
                in_flight_byte_count: 0,
                in_flight_media_count: 0,
                written_media_count: 0,
                written_media_byte_count: 0,
                active_stream_task_count: 0,
                queue_nanoseconds: DurationHistogram::default(),
                write_nanoseconds: DurationHistogram::default(),
            }),
        }
    }

    fn state(&self) -> MutexGuard<'_, MailboxState<Element>> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Hands `element` to the writer or buffers it, waiting for room while the writer is busy.
    /// False when the mailbox is finishing, the element is too large, or too many producers wait.
    pub async fn send(&self, element: Element) -> bool {
        if self.state().finishing {
            return false;
        }
        let element_bytes = (self.byte_count)(&element);
        let element_media_count = (self.media_count)(&element);
        if element_bytes > self.maximum_element_bytes {
            return false;
        }
        // Wait for room while the writer is busy; an element too large for the buffer keeps
        // waiting until the writer parks in `next()` (then it goes straight to it) or the mailbox
        // finishes. It is never refused just because an earlier element left the queue.
        let mut resumed_once = false;
        loop {
            let (id, woken) = {
                let mut state = self.state();
                if resumed_once && state.finishing {
                    return false;
                }
                if state.receiver.is_some() || self.fits(&state, element_bytes) {
                    return self.admit(&mut state, element, element_bytes, element_media_count);
                }
                if state.capacity_waiters.len() >= self.maximum_waiting_senders {
                    return false;
                }
                let (wake, woken) = oneshot::channel();
                let id = state.next_waiter_id;
                state.next_waiter_id += 1;
                state.capacity_waiters.push_back(CapacityWaiter { id, wake, element_bytes });
                (id, woken)
            };
            let mut waiting = WaiterGuard { mailbox: self, id, woken };
            let resumed = (&mut waiting.woken).await.unwrap_or(false);
            drop(waiting);
            if !resumed {
                return false;
            }
            resumed_once = true;
        }
    }

    /// Hands `element` to the parked writer, or buffers it.
    fn admit(
        &self,
        state: &mut MailboxState<Element>,
        element: Element,
        element_bytes: usize,
        element_media_count: usize,
    ) -> bool {
        let now = self.clock.now();
        if let Some((_, receiver)) = state.receiver.take() {
            self.begin_write(state, now, element_bytes, element_media_count, now);
            if receiver.send(Some(element)).is_err() {
                // The writer stopped waiting: nothing will acknowledge this write.
                Self::clear_in_flight(state);
                return false;
            }
            return true;
        }
        if self.fits(state, element_bytes) {
            state.buffered.push_back(BufferedElement {
                element,
                enqueued_at_monotonic_nanoseconds: now,
                byte_count: element_bytes,
                media_count: element_media_count,
            });
            state.buffered_bytes += element_bytes;
            return true;
        }
        false
    }

    /// The next element for the writer, waiting for one; `None` once the mailbox has finished and
    /// drained. Every element returned must be acknowledged with `did_write` before the next call.
    pub async fn next(&self) -> Option<Element> {
        let (id, delivered) = {
            let mut state = self.state();
            debug_assert!(!state.writer_has_in_flight_element, "The screen stream writer must acknowledge each write.");
            if let Some(buffered) = state.buffered.pop_front() {
                state.buffered_bytes -= buffered.byte_count;
                self.resume_capacity_waiter(&mut state);
                let now = self.clock.now();
                self.begin_write(
                    &mut state,
                    buffered.enqueued_at_monotonic_nanoseconds,
                    buffered.byte_count,
                    buffered.media_count,
                    now,
                );
                return Some(buffered.element);
            }
            if state.finishing {
                Self::signal_drain_if_needed(&mut state);
                return None;
            }
            debug_assert!(state.receiver.is_none(), "The screen stream mailbox supports one writer.");
            let (deliver, delivered) = oneshot::channel();
            let id = state.next_waiter_id;
            state.next_waiter_id += 1;
            state.receiver = Some((id, deliver));
            self.resume_capacity_waiter(&mut state);
            (id, delivered)
        };
        let mut parked = ReceiverGuard { mailbox: self, id, delivered };
        let element = (&mut parked.delivered).await.ok().flatten();
        drop(parked);
        element
    }

    /// Acknowledges the element the writer took last.
    pub fn did_write(&self) {
        let mut state = self.state();
        if !state.writer_has_in_flight_element {
            debug_assert!(state.finishing, "The screen stream mailbox has no write in flight.");
            return;
        }
        let now = self.clock.now();
        if let Some(started_at) = state.in_flight_started_at_monotonic_nanoseconds {
            state.write_nanoseconds.record(now.saturating_sub(started_at));
        }
        if state.in_flight_media_count > 0 {
            state.written_media_count = state.written_media_count.saturating_add(state.in_flight_media_count as u64);
            state.written_media_byte_count =
                state.written_media_byte_count.saturating_add(state.in_flight_byte_count as u64);
        }
        Self::clear_in_flight(&mut state);
        Self::signal_drain_if_needed(&mut state);
    }

    /// Stops accepting elements and waits until the writer has written every buffered one.
    pub async fn finish_and_wait(&self) {
        let drained = {
            let mut state = self.state();
            Self::begin_finishing(&mut state);
            if state.buffered.is_empty() && !state.writer_has_in_flight_element {
                Self::signal_drain_if_needed(&mut state);
                return;
            }
            let (drain, drained) = oneshot::channel();
            state.drain_waiters.push(drain);
            drained
        };
        let _ = drained.await;
    }

    /// Stops accepting elements; the writer still gets the buffered ones.
    pub fn finish(&self) {
        let mut state = self.state();
        Self::begin_finishing(&mut state);
        if state.buffered.is_empty() {
            Self::signal_drain_if_needed(&mut state);
        }
    }

    /// Ends without draining. This is the only safe end when the writer failed.
    pub fn abort(&self) {
        let mut state = self.state();
        if state.finishing
            && state.capacity_waiters.is_empty()
            && state.buffered.is_empty()
            && !state.writer_has_in_flight_element
            && state.receiver.is_none()
            && state.drain_waiters.is_empty()
        {
            return;
        }
        state.finishing = true;
        Self::reject_capacity_waiters(&mut state);
        state.buffered.clear();
        state.buffered_bytes = 0;
        Self::clear_in_flight(&mut state);
        if let Some((_, receiver)) = state.receiver.take() {
            let _ = receiver.send(None);
        }
        Self::signal_drain_if_needed(&mut state);
    }

    /// Returns once the mailbox has finished and the writer has written everything it held.
    pub async fn wait_until_drained(&self) {
        let drained = {
            let mut state = self.state();
            if state.finishing && state.buffered.is_empty() && !state.writer_has_in_flight_element {
                return;
            }
            let (drain, drained) = oneshot::channel();
            state.drain_waiters.push(drain);
            drained
        };
        let _ = drained.await;
    }

    pub fn set_active_stream_task_count(&self, count: u64) {
        self.state().active_stream_task_count = count;
    }

    pub fn statistics_snapshot(&self) -> DaemonScreenStreamTransportStatisticsSnapshot {
        let state = self.state();
        DaemonScreenStreamTransportStatisticsSnapshot {
            written_media_count: state.written_media_count,
            written_media_byte_count: state.written_media_byte_count,
            buffered_element_count: state.buffered.len() as u64,
            buffered_byte_count: state.buffered_bytes as u64,
            write_in_flight_count: u64::from(state.writer_has_in_flight_element),
            pending_send_count: state.capacity_waiters.len() as u64,
            active_stream_task_count: state.active_stream_task_count,
            queue_nanoseconds: state.queue_nanoseconds.snapshot(),
            write_nanoseconds: state.write_nanoseconds.snapshot(),
        }
    }

    fn begin_finishing(state: &mut MailboxState<Element>) {
        if state.finishing {
            return;
        }
        state.finishing = true;
        Self::reject_capacity_waiters(state);
        if state.buffered.is_empty()
            && let Some((_, receiver)) = state.receiver.take()
        {
            let _ = receiver.send(None);
        }
    }

    fn begin_write(
        &self,
        state: &mut MailboxState<Element>,
        queued_at: u64,
        byte_count: usize,
        media_count: usize,
        now: u64,
    ) {
        state.writer_has_in_flight_element = true;
        state.in_flight_started_at_monotonic_nanoseconds = Some(now);
        state.in_flight_byte_count = byte_count;
        state.in_flight_media_count = media_count;
        state.queue_nanoseconds.record(now.saturating_sub(queued_at));
    }

    fn clear_in_flight(state: &mut MailboxState<Element>) {
        state.writer_has_in_flight_element = false;
        state.in_flight_started_at_monotonic_nanoseconds = None;
        state.in_flight_byte_count = 0;
        state.in_flight_media_count = 0;
    }

    fn fits(&self, state: &MailboxState<Element>, element_bytes: usize) -> bool {
        element_bytes <= self.maximum_buffered_bytes
            && state.buffered.len() < self.capacity
            && state.buffered_bytes <= self.maximum_buffered_bytes - element_bytes
    }

    /// The oldest waiting sender that can now proceed retries: the writer is parked in `next()`
    /// (any waiter can hand its element over) or the buffer has room for the waiter's element. A
    /// waiter that still could not proceed is not woken, so there is no busy loop and the ones
    /// behind it are not starved.
    fn resume_capacity_waiter(&self, state: &mut MailboxState<Element>) {
        let index = if state.receiver.is_some() {
            (!state.capacity_waiters.is_empty()).then_some(0)
        } else {
            state.capacity_waiters.iter().position(|waiter| self.fits(state, waiter.element_bytes))
        };
        if let Some(waiter) = index.and_then(|index| state.capacity_waiters.remove(index)) {
            let _ = waiter.wake.send(true);
        }
    }

    fn reject_capacity_waiters(state: &mut MailboxState<Element>) {
        for waiter in state.capacity_waiters.drain(..) {
            let _ = waiter.wake.send(false);
        }
    }

    fn signal_drain_if_needed(state: &mut MailboxState<Element>) {
        if !state.finishing || !state.buffered.is_empty() || state.writer_has_in_flight_element {
            return;
        }
        if let Some((_, receiver)) = state.receiver.take() {
            let _ = receiver.send(None);
        }
        for waiter in state.drain_waiters.drain(..) {
            let _ = waiter.send(());
        }
    }
}

/// Takes a producer that stopped waiting out of the waiters, so it no longer counts against the
/// bound; a wake-up it got and did not use goes to the next producer that can proceed.
struct WaiterGuard<'a, Element: Send> {
    mailbox: &'a DaemonScreenStreamOutboundMailbox<Element>,
    id: u64,
    woken: oneshot::Receiver<bool>,
}

impl<Element: Send> Drop for WaiterGuard<'_, Element> {
    fn drop(&mut self) {
        let mut state = self.mailbox.state();
        let before = state.capacity_waiters.len();
        state.capacity_waiters.retain(|waiter| waiter.id != self.id);
        let still_waiting = state.capacity_waiters.len() != before;
        if !still_waiting && self.woken.try_recv() == Ok(true) {
            self.mailbox.resume_capacity_waiter(&mut state);
        }
    }
}

/// Takes a writer that stopped waiting out of the mailbox. An element handed to it and never
/// taken goes back to the front of the buffer, so no element is lost.
struct ReceiverGuard<'a, Element: Send> {
    mailbox: &'a DaemonScreenStreamOutboundMailbox<Element>,
    id: u64,
    delivered: oneshot::Receiver<Option<Element>>,
}

impl<Element: Send> Drop for ReceiverGuard<'_, Element> {
    fn drop(&mut self) {
        let mut state = self.mailbox.state();
        if state.receiver.as_ref().is_some_and(|(id, _)| *id == self.id) {
            state.receiver = None;
            return;
        }
        // An abort in between cleared the write in flight: the element goes with the rest.
        if let Ok(Some(element)) = self.delivered.try_recv()
            && state.writer_has_in_flight_element
        {
            let byte_count = state.in_flight_byte_count;
            let media_count = state.in_flight_media_count;
            let enqueued_at =
                state.in_flight_started_at_monotonic_nanoseconds.unwrap_or_else(|| self.mailbox.clock.now());
            DaemonScreenStreamOutboundMailbox::clear_in_flight(&mut state);
            state.buffered.push_front(BufferedElement {
                element,
                enqueued_at_monotonic_nanoseconds: enqueued_at,
                byte_count,
                media_count,
            });
            state.buffered_bytes += byte_count;
        }
    }
}
