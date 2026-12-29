//! Feeds made of a stream of values (state) or events (flow): each element is encoded as JSON with
//! sorted keys and handed to the hub.

use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::sync::Arc;

use async_trait::async_trait;
use serde::Serialize;
use trail_base::{EventStream, ThrowingEventStream};

use super::{ObservationEmitter, ObservationFeed};
use crate::wire::{ObservationFailure, wire_json};

type Opener<T> = Arc<dyn Fn() -> Pin<Box<dyn Future<Output = Result<T, ObservationFailure>> + Send>> + Send + Sync>;

enum ObservationEncodingSource<Element> {
    Throwing(Opener<ThrowingEventStream<Element, ObservationFailure>>),
    NonThrowing(Opener<EventStream<Element>>),
}

impl<Element: Serialize + Send + 'static> ObservationEncodingSource<Element> {
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        match self {
            Self::Throwing(open) => {
                let mut stream = open().await?;
                while let Some(element) = stream.next().await? {
                    emit.emit(encode(&element)?).await;
                }
            }
            Self::NonThrowing(open) => {
                let mut stream = open().await?;
                while let Some(element) = stream.next().await {
                    emit.emit(encode(&element)?).await;
                }
            }
        }
        Ok(())
    }
}

fn encode<Element: Serialize>(element: &Element) -> Result<Vec<u8>, ObservationFailure> {
    let encoded = serde_json::to_value(element).and_then(|mut payload| {
        trail_api::observation_dates::write_as_numbers(&mut payload);
        wire_json(&payload)
    });
    encoded.map(String::into_bytes).map_err(|error| ObservationFailure::Other(error.to_string()))
}

/// The current value of a state topic, every time it changes.
pub struct StateObservationFeed<Value> {
    source: ObservationEncodingSource<Value>,
    emits_invalidations: bool,
    value: PhantomData<fn() -> Value>,
}

impl<Value: Serialize + Send + 'static> StateObservationFeed<Value> {
    pub fn new(
        values: impl Fn() -> Pin<
            Box<dyn Future<Output = Result<ThrowingEventStream<Value, ObservationFailure>, ObservationFailure>> + Send>,
        > + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            source: ObservationEncodingSource::Throwing(Arc::new(values)),
            emits_invalidations: false,
            value: PhantomData,
        }
    }

    pub(super) fn with_invalidations(mut self, enabled: bool) -> Self {
        self.emits_invalidations = enabled;
        self
    }
}

#[async_trait]
impl<Value: Serialize + Send + 'static> ObservationFeed for StateObservationFeed<Value> {
    fn emits_invalidations(&self) -> bool {
        self.emits_invalidations
    }

    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        self.source.run(emit).await
    }
}

/// The events of a flow topic, in order.
pub struct FlowObservationFeed<Event> {
    source: ObservationEncodingSource<Event>,
    event: PhantomData<fn() -> Event>,
}

impl<Event: Serialize + Send + 'static> FlowObservationFeed<Event> {
    pub fn new(
        events: impl Fn() -> Pin<
            Box<dyn Future<Output = Result<ThrowingEventStream<Event, ObservationFailure>, ObservationFailure>> + Send>,
        > + Send
        + Sync
        + 'static,
    ) -> Self {
        Self { source: ObservationEncodingSource::Throwing(Arc::new(events)), event: PhantomData }
    }

    /// A flow whose source cannot fail.
    pub fn stream(
        events: impl Fn() -> Pin<Box<dyn Future<Output = Result<EventStream<Event>, ObservationFailure>> + Send>>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self { source: ObservationEncodingSource::NonThrowing(Arc::new(events)), event: PhantomData }
    }
}

#[async_trait]
impl<Event: Serialize + Send + 'static> ObservationFeed for FlowObservationFeed<Event> {
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        self.source.run(emit).await
    }
}
