//! One observation shared by every subscriber of its key, and the mailbox of each subscriber.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};

use tokio::sync::{Notify, oneshot};
use tokio::task::JoinHandle;
use trail_base::{TrailError, TrailErrorCode};
use trail_stream::ObservationTopicClass;

use crate::locking::locked;

use super::{ObservationFlowEvent, ObservationKey, ObservationMessage, ObservationOpening, ObservationResume};

/// The mutable part of a shared observation; the hub changes it only under its own lock.
pub(crate) struct SharedObservationState {
    pub(crate) feed_task: Option<JoinHandle<()>>,
    pub(crate) linger_task: Option<JoinHandle<()>>,
    pub(crate) linger_token: Option<u64>,
    pub(crate) attaching: HashSet<u64>,
    pub(crate) first_value_waiters: HashMap<u64, oneshot::Sender<Result<(), TrailError>>>,
    pub(crate) mailboxes: HashMap<u64, Arc<ObservationMailbox>>,
    pub(crate) terminal: Option<ObservationMessage>,
    revision: u64,
    body: Option<Vec<u8>>,
    tip: u64,
    ring: VecDeque<ObservationFlowEvent>,
}

pub(crate) struct SharedObservation {
    pub(crate) key: ObservationKey,
    pub(crate) topic_class: ObservationTopicClass,
    pub(crate) epoch: String,
    pub(crate) generation: u64,
    ring_capacity: usize,
    pub(crate) state: Mutex<SharedObservationState>,
}

impl SharedObservation {
    pub(crate) fn new(
        key: ObservationKey,
        topic_class: ObservationTopicClass,
        epoch: String,
        generation: u64,
        ring_capacity: usize,
    ) -> Self {
        Self {
            key,
            topic_class,
            epoch,
            generation,
            ring_capacity,
            state: Mutex::new(SharedObservationState {
                feed_task: None,
                linger_task: None,
                linger_token: None,
                attaching: HashSet::new(),
                first_value_waiters: HashMap::new(),
                mailboxes: HashMap::new(),
                terminal: None,
                revision: 0,
                body: None,
                tip: 0,
                ring: VecDeque::new(),
            }),
        }
    }
}

impl SharedObservationState {
    pub(crate) fn subscriber_count(&self) -> usize {
        self.attaching.len() + self.mailboxes.len()
    }

    pub(crate) fn has_body(&self) -> bool {
        self.body.is_some()
    }

    pub(crate) fn is_new_state(&self, value: &[u8]) -> bool {
        self.body.as_deref() != Some(value)
    }

    pub(crate) fn accept_state(
        &mut self,
        value: Vec<u8>,
        revision: u64,
        observed_at_monotonic_nanoseconds: u64,
    ) -> ObservationMessage {
        self.revision = revision;
        self.body = Some(value.clone());
        ObservationMessage::State { revision, observed_at_monotonic_nanoseconds, body: value }
    }

    pub(crate) fn accept_event(&mut self, value: Vec<u8>, ring_capacity: usize) -> ObservationFlowEvent {
        self.tip += 1;
        let event = ObservationFlowEvent { offset: self.tip, body: value };
        if ring_capacity > 0 {
            self.ring.push_back(event.clone());
            while self.ring.len() > ring_capacity {
                self.ring.pop_front();
            }
        }
        event
    }

    pub(crate) fn opening(
        &self,
        shared: &SharedObservation,
        resume: Option<&ObservationResume>,
    ) -> Result<ObservationOpening, TrailError> {
        let epoch = shared.epoch.clone();
        match shared.topic_class {
            ObservationTopicClass::State => {
                let Some(body) = &self.body else {
                    return Err(TrailError::new(
                        TrailErrorCode::Internal,
                        "The observation has no value to open with.",
                    )
                    .detail("topic", &shared.key.topic));
                };
                if let Some(resume) = resume
                    && resume.epoch == epoch
                    && resume.position == self.revision
                {
                    return Ok(ObservationOpening::Unchanged { epoch, revision: self.revision });
                }
                Ok(ObservationOpening::Value { epoch, revision: self.revision, body: body.clone() })
            }
            ObservationTopicClass::Flow => {
                let Some(resume) = resume else {
                    return Ok(ObservationOpening::Position {
                        epoch,
                        offset: self.tip,
                        replay: Vec::new(),
                        resync: false,
                    });
                };
                let oldest = self.ring.front().map_or(self.tip + 1, |event| event.offset);
                let covered = resume.epoch == epoch && resume.position <= self.tip && resume.position + 1 >= oldest;
                if !covered {
                    return Ok(ObservationOpening::Position {
                        epoch,
                        offset: self.tip,
                        replay: Vec::new(),
                        resync: true,
                    });
                }
                Ok(ObservationOpening::Position {
                    epoch,
                    offset: resume.position,
                    replay: self.ring.iter().filter(|event| event.offset > resume.position).cloned().collect(),
                    resync: false,
                })
            }
        }
    }
}

impl SharedObservation {
    pub(crate) fn ring_capacity(&self) -> usize {
        self.ring_capacity
    }
}

/// How a mailbox keeps messages its subscriber has not read yet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObservationMailboxPolicy {
    /// Only the newest message: a state subscriber never reads a stale value.
    Latest,
    /// Up to this many; past it, messages are counted and reported as one `dropped`.
    Bounded(usize),
}

struct MailboxState {
    queue: VecDeque<ObservationMessage>,
    pending_dropped: usize,
    closed: bool,
    consumer_cancelled: bool,
}

/// What one subscriber has not read yet.
pub struct ObservationMailbox {
    policy: ObservationMailboxPolicy,
    state: Mutex<MailboxState>,
    readable: Notify,
    on_consumer_cancelled: Box<dyn Fn() + Send + Sync>,
}

impl ObservationMailbox {
    pub fn new(policy: ObservationMailboxPolicy, on_consumer_cancelled: impl Fn() + Send + Sync + 'static) -> Self {
        let policy = match policy {
            ObservationMailboxPolicy::Latest => ObservationMailboxPolicy::Latest,
            ObservationMailboxPolicy::Bounded(capacity) => ObservationMailboxPolicy::Bounded(capacity.max(1)),
        };
        Self {
            policy,
            state: Mutex::new(MailboxState {
                queue: VecDeque::new(),
                pending_dropped: 0,
                closed: false,
                consumer_cancelled: false,
            }),
            readable: Notify::new(),
            on_consumer_cancelled: Box::new(on_consumer_cancelled),
        }
    }

    pub fn deliver(&self, message: ObservationMessage) {
        {
            let mut state = locked(&self.state);
            if state.closed {
                return;
            }
            match self.policy {
                ObservationMailboxPolicy::Latest => {
                    state.queue.clear();
                    state.queue.push_back(message);
                }
                ObservationMailboxPolicy::Bounded(capacity) => {
                    if state.queue.len() >= capacity {
                        state.pending_dropped += 1;
                        return;
                    }
                    if state.pending_dropped > 0 {
                        let count = state.pending_dropped;
                        state.queue.push_back(ObservationMessage::Dropped { count });
                        state.pending_dropped = 0;
                    }
                    state.queue.push_back(message);
                }
            }
        }
        self.readable.notify_one();
    }

    pub fn end(&self, terminal: ObservationMessage) {
        {
            let mut state = locked(&self.state);
            if state.closed {
                return;
            }
            if state.pending_dropped > 0 {
                let count = state.pending_dropped;
                state.queue.push_back(ObservationMessage::Dropped { count });
                state.pending_dropped = 0;
            }
            state.queue.push_back(terminal);
            state.closed = true;
        }
        self.readable.notify_one();
    }

    pub fn finish(&self) {
        {
            let mut state = locked(&self.state);
            state.closed = true;
            state.queue.clear();
            state.pending_dropped = 0;
        }
        self.readable.notify_one();
    }

    pub async fn next(&self) -> Option<ObservationMessage> {
        loop {
            let readable = self.readable.notified();
            {
                let mut state = locked(&self.state);
                if let Some(message) = state.queue.pop_front() {
                    return Some(message);
                }
                if state.closed {
                    return None;
                }
            }
            readable.await;
        }
    }

    /// The subscriber stopped reading: what it had not read is dropped and the hub is told once.
    pub fn consumer_cancelled(&self) {
        let first = {
            let mut state = locked(&self.state);
            let first = !state.consumer_cancelled;
            state.consumer_cancelled = true;
            state.closed = true;
            state.queue.clear();
            state.pending_dropped = 0;
            first
        };
        self.readable.notify_one();
        if first {
            (self.on_consumer_cancelled)();
        }
    }
}
