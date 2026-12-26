//! A single-consumer stream of values pushed from anywhere, with a bounded or unbounded buffer.
//!
//! Producers never wait: a full buffer drops the oldest or the newest value, which is what a live
//! reading wants (a slow reader sees the latest state, never a growing backlog). The stream ends
//! when a producer finishes it or when every producer is gone; dropping it tells the producers.

use std::collections::VecDeque;
use std::fmt;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};

/// What a full buffer does with one more value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Buffering {
    Unbounded,
    /// Keeps the newest `n`, dropping the oldest.
    Newest(usize),
    /// Keeps the oldest `n`, dropping the value being added.
    Oldest(usize),
}

/// Why a stream ended, for its producer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Termination {
    /// A producer finished it, or the last producer went away.
    Finished,
    /// The consumer dropped it.
    Cancelled,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Yielded<T> {
    Enqueued,
    /// The buffer was full: the value it gave up.
    Dropped(T),
    /// Nobody is listening any more: the value given back.
    Terminated(T),
}

type TerminationHandler = Box<dyn FnOnce(Termination) + Send>;

struct State<T> {
    queue: VecDeque<T>,
    buffering: Buffering,
    producers: usize,
    finished: bool,
    consumer_gone: bool,
    waker: Option<Waker>,
    on_termination: Option<TerminationHandler>,
}

struct Shared<T>(Mutex<State<T>>);

impl<T> Shared<T> {
    fn lock(&self) -> MutexGuard<'_, State<T>> {
        // A panic while holding this lock cannot leave the queue half changed.
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn end(&self, termination: Termination) {
        let (waker, handler) = {
            let mut state = self.lock();
            match termination {
                Termination::Finished => {
                    if state.finished {
                        return;
                    }
                    state.finished = true;
                }
                Termination::Cancelled => {
                    state.consumer_gone = true;
                    state.queue.clear();
                }
            }
            (state.waker.take(), state.on_termination.take())
        };
        if let Some(waker) = waker {
            waker.wake();
        }
        // Outside the lock: the handler may push to, or finish, another stream.
        if let Some(handler) = handler {
            handler(termination);
        }
    }
}

/// The producing end. Clones feed the same stream.
pub struct EventSender<T>(Arc<Shared<T>>);

/// The consuming end.
pub struct EventStream<T>(Arc<Shared<T>>);

pub fn event_stream<T>(buffering: Buffering) -> (EventSender<T>, EventStream<T>) {
    let shared = Arc::new(Shared(Mutex::new(State {
        queue: VecDeque::new(),
        buffering,
        producers: 1,
        finished: false,
        consumer_gone: false,
        waker: None,
        on_termination: None,
    })));
    (EventSender(shared.clone()), EventStream(shared))
}

impl<T> EventSender<T> {
    pub fn send(&self, value: T) -> Yielded<T> {
        let mut state = self.0.lock();
        if state.finished || state.consumer_gone {
            return Yielded::Terminated(value);
        }
        let outcome = match state.buffering {
            Buffering::Unbounded => {
                state.queue.push_back(value);
                Yielded::Enqueued
            }
            Buffering::Newest(limit) => {
                state.queue.push_back(value);
                if state.queue.len() > limit {
                    state.queue.pop_front().map_or(Yielded::Enqueued, Yielded::Dropped)
                } else {
                    Yielded::Enqueued
                }
            }
            Buffering::Oldest(limit) if state.queue.len() >= limit => Yielded::Dropped(value),
            Buffering::Oldest(_) => {
                state.queue.push_back(value);
                Yielded::Enqueued
            }
        };
        let waker = state.waker.take();
        drop(state);
        if let Some(waker) = waker {
            waker.wake();
        }
        outcome
    }

    /// Ends the stream after the values already buffered.
    pub fn finish(&self) {
        self.0.end(Termination::Finished);
    }

    /// Called once when the stream ends, whichever side ends it. A stream that already ended calls
    /// it now.
    pub fn on_termination(&self, handler: impl FnOnce(Termination) + Send + 'static) {
        let already = {
            let mut state = self.0.lock();
            if state.finished {
                Some(Termination::Finished)
            } else if state.consumer_gone {
                Some(Termination::Cancelled)
            } else {
                state.on_termination = Some(Box::new(handler));
                return;
            }
        };
        if let Some(termination) = already {
            handler(termination);
        }
    }

    pub fn is_terminated(&self) -> bool {
        let state = self.0.lock();
        state.finished || state.consumer_gone
    }
}

impl<T, E> EventSender<Result<T, E>> {
    /// Ends the stream with `error`, after the values already buffered and whatever room the buffer
    /// has left: a source that counts what its bound gave up can still say why it ended. A stream
    /// that already ended keeps how it ended.
    pub fn fail(&self, error: E) {
        {
            let mut state = self.0.lock();
            if state.finished || state.consumer_gone {
                return;
            }
            state.queue.push_back(Err(error));
        }
        self.finish();
    }
}

impl<T> Clone for EventSender<T> {
    fn clone(&self) -> Self {
        self.0.lock().producers += 1;
        Self(self.0.clone())
    }
}

impl<T> Drop for EventSender<T> {
    fn drop(&mut self) {
        let last = {
            let mut state = self.0.lock();
            state.producers -= 1;
            state.producers == 0
        };
        if last {
            self.0.end(Termination::Finished);
        }
    }
}

impl<T> EventStream<T> {
    /// The next value, or `None` once the stream ended. Safe to drop at any time: a value is taken
    /// from the buffer only when it is returned.
    pub async fn next(&mut self) -> Option<T> {
        std::future::poll_fn(|context| self.poll(context)).await
    }

    /// A value that is already buffered.
    pub fn try_next(&mut self) -> Option<T> {
        self.0.lock().queue.pop_front()
    }

    fn poll(&mut self, context: &mut Context<'_>) -> Poll<Option<T>> {
        let mut state = self.0.lock();
        if let Some(value) = state.queue.pop_front() {
            return Poll::Ready(Some(value));
        }
        if state.finished {
            return Poll::Ready(None);
        }
        state.waker = Some(context.waker().clone());
        Poll::Pending
    }
}

impl<T> futures_core::Stream for EventStream<T> {
    type Item = T;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<T>> {
        self.poll(context)
    }
}

impl<T> Drop for EventStream<T> {
    fn drop(&mut self) {
        self.0.end(Termination::Cancelled);
    }
}

/// The producing end of a stream that can end with an error.
pub struct ThrowingEventSender<T, E> {
    values: EventSender<T>,
    failure: Arc<Mutex<Option<E>>>,
}

/// The consuming end of a stream that can end with an error.
pub struct ThrowingEventStream<T, E> {
    values: EventStream<T>,
    failure: Arc<Mutex<Option<E>>>,
}

/// Like [`event_stream`], for a source that can fail: the values already buffered are delivered
/// first, then the error, once.
pub fn throwing_event_stream<T, E>(buffering: Buffering) -> (ThrowingEventSender<T, E>, ThrowingEventStream<T, E>) {
    let (sender, stream) = event_stream(buffering);
    let failure = Arc::new(Mutex::new(None));
    (ThrowingEventSender { values: sender, failure: failure.clone() }, ThrowingEventStream { values: stream, failure })
}

impl<T, E> ThrowingEventSender<T, E> {
    pub fn send(&self, value: T) -> Yielded<T> {
        self.values.send(value)
    }

    pub fn finish(&self) {
        self.values.finish();
    }

    /// Ends the stream with `error`. A stream that already ended keeps how it ended.
    pub fn fail(&self, error: E) {
        {
            let mut failure = self.failure.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if self.values.is_terminated() || failure.is_some() {
                return;
            }
            *failure = Some(error);
        }
        self.values.finish();
    }

    pub fn on_termination(&self, handler: impl FnOnce(Termination) + Send + 'static) {
        self.values.on_termination(handler);
    }

    pub fn is_terminated(&self) -> bool {
        self.values.is_terminated()
    }
}

impl<T, E> Clone for ThrowingEventSender<T, E> {
    fn clone(&self) -> Self {
        Self { values: self.values.clone(), failure: self.failure.clone() }
    }
}

impl<T, E> ThrowingEventStream<T, E> {
    /// The next value, `None` at a normal end, or the error the source ended with.
    pub async fn next(&mut self) -> Result<Option<T>, E> {
        match self.values.next().await {
            Some(value) => Ok(Some(value)),
            None => self.failure.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().map_or(Ok(None), Err),
        }
    }

    pub fn try_next(&mut self) -> Option<T> {
        self.values.try_next()
    }
}

impl<T, E: Unpin> futures_core::Stream for ThrowingEventStream<T, E> {
    type Item = Result<T, E>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.values.poll(context).map(|value| match value {
            Some(value) => Some(Ok(value)),
            None => self.failure.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().map(Err),
        })
    }
}

impl<T, E> fmt::Debug for ThrowingEventSender<T, E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ThrowingEventSender")
    }
}

impl<T, E> fmt::Debug for ThrowingEventStream<T, E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ThrowingEventStream")
    }
}

impl<T> fmt::Debug for EventSender<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("EventSender")
    }
}

impl<T> fmt::Debug for EventStream<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("EventStream")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex as StdMutex;

    fn recorder() -> (Arc<StdMutex<Vec<Termination>>>, impl Fn() -> TerminationHandler) {
        let seen = Arc::new(StdMutex::new(Vec::new()));
        let target = seen.clone();
        (seen, move || {
            let target = target.clone();
            Box::new(move |termination| target.lock().unwrap().push(termination))
        })
    }

    #[tokio::test]
    async fn delivers_in_order_and_ends_after_the_buffered_values() {
        let (sender, mut stream) = event_stream(Buffering::Unbounded);
        for value in 1..=3 {
            assert_eq!(sender.send(value), Yielded::Enqueued);
        }
        sender.finish();
        assert_eq!(sender.send(4), Yielded::Terminated(4));
        assert_eq!(stream.next().await, Some(1));
        assert_eq!(stream.next().await, Some(2));
        assert_eq!(stream.next().await, Some(3));
        assert_eq!(stream.next().await, None);
    }

    #[tokio::test]
    async fn newest_drops_the_oldest_and_oldest_refuses_the_new_one() {
        let (sender, mut stream) = event_stream(Buffering::Newest(2));
        sender.send(1);
        sender.send(2);
        assert_eq!(sender.send(3), Yielded::Dropped(1));
        assert_eq!((stream.next().await, stream.next().await), (Some(2), Some(3)));

        let (sender, mut stream) = event_stream(Buffering::Oldest(1));
        sender.send(1);
        assert_eq!(sender.send(2), Yielded::Dropped(2));
        assert_eq!(stream.next().await, Some(1));
    }

    #[tokio::test]
    async fn a_waiting_reader_wakes_and_the_last_producer_ends_the_stream() {
        let (sender, mut stream) = event_stream(Buffering::Newest(1));
        let other = sender.clone();
        let reader = tokio::spawn(async move { (stream.next().await, stream.next().await) });
        tokio::task::yield_now().await;
        sender.send("value");
        drop(sender);
        assert!(!other.is_terminated());
        drop(other);
        assert_eq!(reader.await.unwrap(), (Some("value"), None));
    }

    #[tokio::test]
    async fn an_error_arrives_once_after_the_buffered_values_even_when_only_the_newest_is_kept() {
        let (sender, mut stream) = throwing_event_stream(Buffering::Newest(1));
        sender.send(1);
        sender.send(2);
        sender.fail("lost");
        sender.fail("ignored");
        assert_eq!(sender.send(3), Yielded::Terminated(3));
        assert_eq!(stream.next().await, Ok(Some(2)));
        assert_eq!(stream.next().await, Err("lost"));
        assert_eq!(stream.next().await, Ok(None));

        let (sender, mut stream) = throwing_event_stream::<u8, &str>(Buffering::Unbounded);
        sender.finish();
        sender.fail("too late");
        assert_eq!(stream.next().await, Ok(None));
    }

    #[tokio::test]
    async fn a_failure_among_the_values_gets_in_past_a_full_buffer_and_ends_the_stream() {
        let (sender, mut stream) = event_stream(Buffering::Oldest(1));
        sender.send(Ok(1));
        assert_eq!(sender.send(Ok(2)), Yielded::Dropped(Ok(2)));
        sender.fail("lost");
        sender.fail("ignored");
        assert_eq!(sender.send(Ok(3)), Yielded::Terminated(Ok(3)));
        assert_eq!((stream.next().await, stream.next().await), (Some(Ok(1)), Some(Err("lost"))));
        assert_eq!(stream.next().await, None);
    }

    #[test]
    fn the_termination_handler_runs_once_with_the_side_that_ended_it() {
        let (seen, handler) = recorder();
        let (sender, stream) = event_stream::<u8>(Buffering::Unbounded);
        sender.on_termination(handler());
        drop(stream);
        sender.finish();
        assert_eq!(*seen.lock().unwrap(), [Termination::Cancelled]);

        let (seen, handler) = recorder();
        let (sender, stream) = event_stream::<u8>(Buffering::Unbounded);
        sender.on_termination(handler());
        sender.finish();
        drop(stream);
        assert_eq!(*seen.lock().unwrap(), [Termination::Finished]);

        let (seen, handler) = recorder();
        let (sender, stream) = event_stream::<u8>(Buffering::Unbounded);
        drop(stream);
        sender.on_termination(handler());
        assert_eq!(*seen.lock().unwrap(), [Termination::Cancelled]);
    }
}
