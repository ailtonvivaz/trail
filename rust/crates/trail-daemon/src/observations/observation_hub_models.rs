//! The values of the observation hub: what is observed, how a subscription opens and what it
//! receives.

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError};
use trail_stream::ObservationTopicClass;

use super::{ObservationMailbox, ObservationSubscriptionCloser};
use crate::wire::ObservationFailure;

/// One shared observation: a topic, its device and its parameters.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ObservationKey {
    pub topic: String,
    pub device_id: Option<DeviceId>,
    pub parameters: BTreeMap<String, String>,
}

impl ObservationKey {
    pub fn new(topic: impl Into<String>, device_id: Option<DeviceId>, parameters: BTreeMap<String, String>) -> Self {
        Self { topic: topic.into(), device_id, parameters }
    }

    pub fn topic(topic: impl Into<String>) -> Self {
        Self::new(topic, None, BTreeMap::new())
    }
}

/// What hands one encoded value or event over.
type EmitFunction = dyn Fn(Vec<u8>) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync;

/// Hands an encoded value or event to the hub.
#[derive(Clone)]
pub struct ObservationEmitter {
    emit: Arc<EmitFunction>,
}

impl ObservationEmitter {
    pub fn new(emit: impl Fn(Vec<u8>) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync + 'static) -> Self {
        Self { emit: Arc::new(emit) }
    }

    pub async fn emit(&self, body: Vec<u8>) {
        (self.emit)(body).await;
    }
}

/// The source of one shared observation: it emits until it ends or is dropped.
#[async_trait]
pub trait ObservationFeed: Send + Sync {
    /// Some sources also signal a change to details outside the encoded snapshot.
    /// They suppress ordinary duplicate reads before emitting a new revision.
    fn emits_invalidations(&self) -> bool {
        false
    }

    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure>;
}

/// Where a reconnecting subscriber left off.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ObservationResume {
    pub epoch: String,
    pub position: u64,
}

/// What a subscription starts with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ObservationOpening {
    Value { epoch: String, revision: u64, body: Vec<u8> },
    Unchanged { epoch: String, revision: u64 },
    Position { epoch: String, offset: u64, replay: Vec<ObservationFlowEvent>, resync: bool },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ObservationFlowEvent {
    pub offset: u64,
    pub body: Vec<u8>,
}

/// What a subscriber receives after its opening.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ObservationMessage {
    State { revision: u64, observed_at_monotonic_nanoseconds: u64, body: Vec<u8> },
    Event(ObservationFlowEvent),
    Dropped { count: usize },
    Ended { reason: ObservationEndReason, error: Option<TrailError> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ObservationEndReason {
    SourceEnded,
    DeviceGone,
    Error,
}

impl ObservationEndReason {
    pub const ALL: [Self; 3] = [Self::SourceEnded, Self::DeviceGone, Self::Error];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::SourceEnded => "sourceEnded",
            Self::DeviceGone => "deviceGone",
            Self::Error => "error",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|reason| reason.as_str() == raw)
    }
}

/// The messages of one subscription. Dropping it leaves the observation.
pub struct ObservationMessages {
    mailbox: Arc<ObservationMailbox>,
}

impl ObservationMessages {
    pub(crate) fn new(mailbox: Arc<ObservationMailbox>) -> Self {
        Self { mailbox }
    }

    /// The next message; `None` once the subscription is over.
    pub async fn next(&mut self) -> Option<ObservationMessage> {
        self.mailbox.next().await
    }
}

impl Drop for ObservationMessages {
    fn drop(&mut self) {
        self.mailbox.consumer_cancelled();
    }
}

/// One subscriber's view of a shared observation.
pub struct ObservationSubscription {
    pub opening: ObservationOpening,
    pub messages: ObservationMessages,
    closer: ObservationSubscriptionCloser,
}

impl ObservationSubscription {
    pub(crate) fn new(
        opening: ObservationOpening,
        messages: ObservationMessages,
        closer: ObservationSubscriptionCloser,
    ) -> Self {
        Self { opening, messages, closer }
    }

    /// What closes this subscription from elsewhere.
    pub fn closer(&self) -> ObservationSubscriptionCloser {
        self.closer.clone()
    }

    pub fn close(&self) {
        self.closer.close();
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ObservationInventoryEntry {
    pub key: ObservationKey,
    pub topic_class: ObservationTopicClass,
    pub subscribers: usize,
    pub epoch: String,
}
