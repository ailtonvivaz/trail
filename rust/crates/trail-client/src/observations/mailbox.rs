//! One consumer's pending elements. The connection puts into it under a lock and never waits.
//!
//! A state value replaces a state value the consumer has not taken yet (latest-only), but only when
//! that value is the last pending element: a value is never moved across `Stale`/`Current` (which
//! speak about the value before them) nor across anything else. Flow elements are kept in order
//! without a bound here: the daemon already bounds them and counts its drops.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};

use super::topic::TrailObserved;
use crate::{TrailClientError, TrailClientResult};

struct State<V> {
    queue: VecDeque<TrailObserved<V>>,
    /// No more elements come in; the consumer drains what is queued, then gets `failure`.
    finished: bool,
    failure: Option<TrailClientError>,
    waker: Option<Waker>,
}

pub(super) struct Mailbox<V>(Mutex<State<V>>);

impl<V> Mailbox<V> {
    pub(super) fn new() -> Self {
        Self(Mutex::new(State { queue: VecDeque::new(), finished: false, failure: None, waker: None }))
    }

    fn lock(&self) -> MutexGuard<'_, State<V>> {
        // A panic while holding this lock cannot leave the queue half changed.
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(super) fn push(&self, element: TrailObserved<V>) {
        let waker = {
            let mut state = self.lock();
            if state.finished {
                return;
            }
            match state.queue.back_mut() {
                Some(last @ TrailObserved::Value { .. }) if matches!(element, TrailObserved::Value { .. }) => {
                    *last = element;
                }
                _ => state.queue.push_back(element),
            }
            state.waker.take()
        };
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    /// The stream ends after what is already queued: normally, or by yielding `failure`.
    pub(super) fn finish(&self, failure: Option<TrailClientError>) {
        let waker = {
            let mut state = self.lock();
            if state.finished {
                return;
            }
            state.finished = true;
            state.failure = failure;
            state.waker.take()
        };
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    /// The failure is delivered once; the stream is over after it.
    pub(super) fn poll(&self, context: &mut Context<'_>) -> Poll<Option<TrailClientResult<TrailObserved<V>>>> {
        let mut state = self.lock();
        if let Some(element) = state.queue.pop_front() {
            return Poll::Ready(Some(Ok(element)));
        }
        if state.finished {
            return Poll::Ready(state.failure.take().map(Err));
        }
        state.waker = Some(context.waker().clone());
        Poll::Pending
    }
}
