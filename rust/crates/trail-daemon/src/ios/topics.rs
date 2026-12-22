//! The provider's part in `/v0/observations`: every topic of an iOS device is the provider's, and a
//! topic about all devices is one value out of both.

use std::collections::HashSet;
use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::sync::mpsc;
use trail_api as api;
use trail_base::TrailError;
use trail_client::observations::{TrailObservationTopic, TrailObserved};
use trail_ios::{ContractTopic, IosProvider, TOPICS, contract_topic};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::ObservationTopicClass;

use crate::observations::{
    ObservationEmitter, ObservationFeed, ObservationKey, ObservationTopicDescriptor, ObservationTopicRegistry,
    ObservationTopicScope,
};
use crate::transport::not_served_error;
use crate::wire::{ObservationFailure, wire_json};

static LOG: Logger = Logger::new(Area::Daemon, "ios-provider");

/// The registry of `own` where an iOS device's topics come from the provider, also those this
/// process has no source of its own for.
pub(super) fn with_ios(own: &ObservationTopicRegistry, provider: &Arc<IosProvider>) -> ObservationTopicRegistry {
    let own_names: HashSet<&str> = own.all().iter().map(|descriptor| descriptor.name.as_str()).collect();
    let of_provider = TOPICS.iter().filter(|topic| topic.is_device && !own_names.contains(topic.name));
    let descriptors = own
        .all()
        .iter()
        .filter(|descriptor| !OF_PROVIDER.contains(&descriptor.name.as_str()))
        .map(|descriptor| match (contract_topic(&descriptor.name), merge_of(&descriptor.name)) {
            (Some(topic), _) if topic.is_device => device_topic(topic, Some(descriptor.clone()), provider),
            (Some(topic), Some(merge)) => merged_topic(topic, descriptor.clone(), merge, provider),
            _ => descriptor.clone(),
        })
        .chain(of_provider.map(|topic| device_topic(topic, None, provider)))
        .chain(OF_PROVIDER.iter().filter_map(|name| contract_topic(name)).map(|topic| provider_topic(topic, provider)))
        .collect();
    ObservationTopicRegistry::new(descriptors)
}

/// The topics about the whole host that only the provider has: the microphone of the simulators and
/// the Mac's audio inputs.
const OF_PROVIDER: [&str; 2] = ["microphoneDriver", "microphoneInputLevel"];

fn provider_topic(topic: &'static ContractTopic, provider: &Arc<IosProvider>) -> ObservationTopicDescriptor {
    let provider = provider.clone();
    ObservationTopicDescriptor {
        name: topic.name.to_owned(),
        topic_class: ObservationTopicClass::State,
        scope: ObservationTopicScope::Global,
        make_feed: Arc::new(move |key, _| {
            let feed = ProviderFeed { provider: provider.clone(), topic: topic.name, key };
            Box::pin(async move { Ok(Arc::new(feed) as Arc<dyn ObservationFeed>) })
        }),
    }
}

fn device_topic(
    topic: &'static ContractTopic,
    own: Option<ObservationTopicDescriptor>,
    provider: &Arc<IosProvider>,
) -> ObservationTopicDescriptor {
    let provider = provider.clone();
    ObservationTopicDescriptor {
        name: topic.name.to_owned(),
        topic_class: if topic.is_flow { ObservationTopicClass::Flow } else { ObservationTopicClass::State },
        scope: ObservationTopicScope::Device,
        make_feed: Arc::new(move |key, client| {
            if key.device_id.as_ref().is_some_and(|device_id| trail_ios::is_ios(device_id.as_str())) {
                let feed = ProviderFeed { provider: provider.clone(), topic: topic.name, key };
                return Box::pin(async move { Ok(Arc::new(feed) as Arc<dyn ObservationFeed>) });
            }
            match &own {
                Some(own) => (own.make_feed)(key, client),
                None => Box::pin(async move { Err(not_served_error(topic.name).into()) }),
            }
        }),
    }
}

/// A topic of the provider, value by value as the provider sends it.
struct ProviderFeed {
    provider: Arc<IosProvider>,
    topic: &'static str,
    key: ObservationKey,
}

#[async_trait]
impl ObservationFeed for ProviderFeed {
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        let device_id = self.key.device_id.as_ref().map(|device_id| device_id.as_str());
        let mut observed =
            self.provider.observe(TrailObservationTopic::raw(self.topic, device_id, self.key.parameters.clone()));
        while let Some(observed) = observed.next().await {
            match observed.map_err(TrailError::from)? {
                TrailObserved::Value { value, .. } | TrailObserved::Event { value, .. } => {
                    emit.emit(String::from(Box::<str>::from(value)).into_bytes()).await;
                }
                TrailObserved::Stale(error) => LOG.debug(
                    "A topic of the iOS provider is reconnecting",
                    &[("topic", LogValue::public(self.topic)), ("error", LogValue::error(&error))],
                ),
                TrailObserved::Dropped { count } => LOG.debug(
                    "The iOS provider dropped events",
                    &[("topic", LogValue::public(self.topic)), ("count", LogValue::public(count))],
                ),
                TrailObserved::Resynchronized | TrailObserved::Current => {}
            }
        }
        Ok(())
    }
}

/// The value of this process and the provider's, or why it has none, as one.
type Merge = fn(&[u8], Result<&str, &TrailError>) -> Result<Vec<u8>, ObservationFailure>;

fn merge_of(topic: &str) -> Option<Merge> {
    match topic {
        "devices" => Some(|own, ios| {
            let ios = ios.map_err(Clone::clone).and_then(|value| Ok(trail_ios::ios_devices(parsed(value.as_bytes())?)));
            encoded(&trail_ios::merged_devices(parsed(own)?, ios)?)
        }),
        "sessions" => Some(|own, ios| {
            let Ok(ios) = ios else { return Ok(own.to_vec()) };
            let (own, ios): (SessionsValue, SessionsValue) = (parsed(own)?, parsed(ios.as_bytes())?);
            encoded(&SessionsValue { snapshots: trail_ios::sessions(own.snapshots, ios.snapshots) })
        }),
        "hostReadiness" => Some(|own, ios| {
            let Ok(ios) = ios else { return Ok(own.to_vec()) };
            encoded(&trail_ios::host_readiness(parsed(own)?, parsed(ios.as_bytes())?))
        }),
        _ => None,
    }
}

#[derive(Serialize, Deserialize)]
struct SessionsValue {
    snapshots: Vec<api::SessionSnapshot>,
}

fn parsed<'a, T: Deserialize<'a>>(value: &'a [u8]) -> Result<T, TrailError> {
    serde_json::from_slice(value).map_err(|error| {
        LOG.warning("A value to merge could not be read", &[("cause", LogValue::private(error))]);
        TrailError::new(trail_base::TrailErrorCode::ProtocolMismatch, "The iOS provider sent an unknown value.")
    })
}

fn encoded(value: &impl Serialize) -> Result<Vec<u8>, ObservationFailure> {
    wire_json(value).map(String::into_bytes).map_err(|error| ObservationFailure::Other(error.to_string()))
}

fn merged_topic(
    topic: &'static ContractTopic,
    own: ObservationTopicDescriptor,
    merge: Merge,
    provider: &Arc<IosProvider>,
) -> ObservationTopicDescriptor {
    let provider = provider.clone();
    let make_own = own.make_feed.clone();
    ObservationTopicDescriptor {
        make_feed: Arc::new(move |key, client| {
            let own = make_own(key, client);
            let provider = provider.clone();
            Box::pin(async move {
                Ok(Arc::new(MergedFeed { own: own.await?, provider, topic: topic.name, merge })
                    as Arc<dyn ObservationFeed>)
            })
        }),
        ..own
    }
}

struct MergedFeed {
    own: Arc<dyn ObservationFeed>,
    provider: Arc<IosProvider>,
    topic: &'static str,
    merge: Merge,
}

#[async_trait]
impl ObservationFeed for MergedFeed {
    /// The first value waits for the provider's part, or for the news that it has none: a client
    /// must not take a list without its iOS devices for the whole one.
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        let (sender, mut own_values) = mpsc::unbounded_channel();
        let own = self.own.run(ObservationEmitter::new(move |body| {
            // The receiver lives as long as this run.
            let _ = sender.send(body);
            Box::pin(std::future::ready(()))
        }));
        tokio::pin!(own);
        let mut observed =
            self.provider.observe::<Box<RawValue>>(TrailObservationTopic::raw(self.topic, None, Default::default()));
        let mut follows = true;
        let mut current: Option<Vec<u8>> = None;
        let mut ios: Option<Result<Box<RawValue>, TrailError>> = None;
        loop {
            tokio::select! {
                ended = &mut own => return ended,
                Some(body) = own_values.recv() => current = Some(body),
                part = observed.next(), if follows => match part {
                    Some(Ok(TrailObserved::Value { value, .. })) => ios = Some(Ok(value)),
                    // The last value stands while the provider comes back.
                    Some(Ok(TrailObserved::Stale(error))) if ios.is_none() => ios = Some(Err(error.into())),
                    Some(Ok(_)) => continue,
                    Some(Err(error)) => {
                        LOG.warning(
                            "The iOS part of a topic ended",
                            &[("topic", LogValue::public(self.topic)), ("error", LogValue::error(&error))],
                        );
                        follows = false;
                        ios = Some(Err(error.into()));
                    }
                    None => {
                        follows = false;
                        ios.get_or_insert_with(|| Err(not_served_error(self.topic)));
                    }
                },
            }
            let (Some(own), Some(ios)) = (&current, &ios) else { continue };
            emit.emit((self.merge)(own, ios.as_ref().map(|value| value.get()))?).await;
        }
    }
}
