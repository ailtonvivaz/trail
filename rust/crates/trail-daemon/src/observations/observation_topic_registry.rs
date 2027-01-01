//! The topics of `/v0/observations`: what each one is called, how it behaves and how its feed is
//! made. A topic is registered here only when the daemon has its real source.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use trail_base::{Buffering, OwnedTask, ThrowingEventSender, ThrowingEventStream, throwing_event_stream};
use trail_daemon_application::DaemonApplication;
use trail_logging::{Area, LogValue, Logger};
use trail_remote::RemoteAccessService;
use trail_stream::ObservationTopicClass;

use super::topics::{remote_access, topics};
use super::{ObservationFeed, ObservationHub, ObservationKey};
use crate::wire::ObservationFailure;

static LOG: Logger = Logger::new(Area::Daemon, "observations");

/// Whether a topic is observed per device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ObservationTopicScope {
    Global,
    Device,
}

impl ObservationTopicScope {
    pub const ALL: [Self; 2] = [Self::Global, Self::Device];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Global => "global",
            Self::Device => "device",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|scope| scope.as_str() == raw)
    }
}

/// Who subscribed, as a feed that acts on a client's behalf names it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ObservationClientIdentity {
    pub kind: String,
    pub instance_id: String,
}

/// Makes the feed of one key for one client.
pub type ObservationTopicFeedFactory = Arc<
    dyn Fn(
            ObservationKey,
            ObservationClientIdentity,
        ) -> Pin<Box<dyn Future<Output = Result<Arc<dyn ObservationFeed>, ObservationFailure>> + Send>>
        + Send
        + Sync,
>;

#[derive(Clone)]
pub struct ObservationTopicDescriptor {
    pub name: String,
    pub topic_class: ObservationTopicClass,
    pub scope: ObservationTopicScope,
    pub make_feed: ObservationTopicFeedFactory,
}

/// The topics one connection may subscribe to.
#[derive(Clone, Default)]
pub struct ObservationTopicRegistry {
    descriptors: Vec<ObservationTopicDescriptor>,
    by_name: HashMap<String, usize>,
}

impl ObservationTopicRegistry {
    /// The client instance a feed names when it acts on its own.
    pub const OBSERVER_CLIENT_INSTANCE_ID: &'static str = trail_daemon_application::OBSERVER_CLIENT_INSTANCE_ID;
    /// The correlation id of payloads a feed builds.
    pub const PAYLOAD_CORRELATION_ID: &'static str = "observation";

    /// A registry of `descriptors`; of two with one name, the first is kept.
    pub fn new(descriptors: Vec<ObservationTopicDescriptor>) -> Self {
        let mut by_name = HashMap::new();
        for (index, descriptor) in descriptors.iter().enumerate() {
            by_name.entry(descriptor.name.clone()).or_insert(index);
        }
        Self { descriptors, by_name }
    }

    pub fn descriptor(&self, name: &str) -> Option<&ObservationTopicDescriptor> {
        self.by_name.get(name).map(|index| &self.descriptors[*index])
    }

    pub fn all(&self) -> &[ObservationTopicDescriptor] {
        &self.descriptors
    }

    pub fn restricted(&self, names: &HashSet<String>) -> Self {
        Self::new(self.descriptors.iter().filter(|descriptor| names.contains(&descriptor.name)).cloned().collect())
    }

    /// The topics this daemon serves, each over a source of `application`.
    pub fn standard(application: &Arc<DaemonApplication>) -> Self {
        Self::new(topics(application))
    }

    /// Only a daemon with a remote access service offers its local status topic.
    pub fn with_remote_access(mut self, service: &Arc<RemoteAccessService>) -> Self {
        self.descriptors.push(remote_access(service));
        Self::new(self.descriptors)
    }

    /// A stream fed by `produce`: it ends when `produce` returns or is cancelled, and fails with
    /// its error otherwise. Dropping the stream cancels `produce`.
    pub fn relay<Value, Produce, Fut>(
        buffering_newest: bool,
        produce: Produce,
    ) -> ThrowingEventStream<Value, ObservationFailure>
    where
        Value: Send + 'static,
        Produce: FnOnce(ThrowingEventSender<Value, ObservationFailure>) -> Fut,
        Fut: Future<Output = Result<(), ObservationFailure>> + Send + 'static,
    {
        let (sender, stream) =
            throwing_event_stream(if buffering_newest { Buffering::Newest(1) } else { Buffering::Unbounded });
        let running = produce(sender.clone());
        let relayed = sender.clone();
        let task = OwnedTask::spawn(async move {
            match running.await {
                Ok(()) | Err(ObservationFailure::Cancelled) => relayed.finish(),
                Err(error) => {
                    LOG.debug(
                        "Observation feed source ended with an error",
                        &[("error.type", LogValue::public(error.type_name()))],
                    );
                    relayed.fail(error);
                }
            }
        });
        sender.on_termination(move |_| drop(task));
        stream
    }
}

/// What one `/v0/observations` connection serves.
#[derive(Clone)]
pub struct DaemonObservationChannelContext {
    pub hub: ObservationHub,
    pub registry: ObservationTopicRegistry,
    pub daemon_boot_id: String,
}

impl DaemonObservationChannelContext {
    pub fn restricted(&self, names: &HashSet<String>) -> Self {
        Self {
            hub: self.hub.clone(),
            registry: self.registry.restricted(names),
            daemon_boot_id: self.daemon_boot_id.clone(),
        }
    }
}
