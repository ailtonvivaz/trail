//! A named subscription on the observation channel and what its stream yields.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::Arc;

use serde::Deserialize;
use serde::de::DeserializeOwned;

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

/// Which member of an observation message carries the topic payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrailObservationPayloadKey {
    /// State topics.
    Value,
    /// Flow topics.
    Event,
}

type Decode<V> = dyn Fn(&str, TrailObservationPayloadKey) -> TrailClientResult<V> + Send + Sync;

/// A topic only says what to watch and how to decode its payload; [`crate::TrailClient::observe`]
/// owns the connection, the cursor and the reconnects.
pub struct TrailObservationTopic<V> {
    pub name: &'static str,
    pub device_id: Option<String>,
    pub parameters: BTreeMap<String, String>,
    /// Reads the payload straight from the whole wire message the daemon sent.
    decode: Arc<Decode<V>>,
}

impl<V> Clone for TrailObservationTopic<V> {
    fn clone(&self) -> Self {
        Self {
            name: self.name,
            device_id: self.device_id.clone(),
            parameters: self.parameters.clone(),
            decode: self.decode.clone(),
        }
    }
}

impl<V> fmt::Debug for TrailObservationTopic<V> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TrailObservationTopic")
            .field("name", &self.name)
            .field("device_id", &self.device_id)
            .field("parameters", &self.parameters)
            .finish_non_exhaustive()
    }
}

/// The message seen through its payload members only; every other member is ignored.
#[derive(Deserialize)]
struct Envelope<P> {
    value: Option<P>,
    event: Option<P>,
}

impl<V: 'static> TrailObservationTopic<V> {
    /// A topic whose payload is the wire type `W`, mapped to what the stream yields.
    pub(super) fn mapped<W, F>(
        name: &'static str,
        device_id: Option<&str>,
        parameters: BTreeMap<String, String>,
        map: F,
    ) -> Self
    where
        W: DeserializeOwned,
        F: Fn(W) -> TrailClientResult<V> + Send + Sync + 'static,
    {
        let decode = move |message: &str, key: TrailObservationPayloadKey| {
            let message = trail_api::observation_dates::read_as_texts(message);
            let envelope: Envelope<W> = serde_json::from_str(&message).map_err(|_| decoding_error(name))?;
            let payload = match key {
                TrailObservationPayloadKey::Value => envelope.value,
                TrailObservationPayloadKey::Event => envelope.event,
            };
            map(payload.ok_or_else(|| decoding_error(name))?)
        };
        Self { name, device_id: device_id.map(str::to_owned), parameters, decode: Arc::new(decode) }
    }

    pub fn decode(&self, message: &str, key: TrailObservationPayloadKey) -> TrailClientResult<V> {
        (self.decode)(message, key)
    }
}

impl<V: DeserializeOwned + 'static> TrailObservationTopic<V> {
    /// A topic that yields its wire payload as it is.
    pub(super) fn plain(name: &'static str, device_id: Option<&str>, parameters: BTreeMap<String, String>) -> Self {
        Self::mapped(name, device_id, parameters, Ok)
    }

    /// A topic with no date in it, whose payload is read number for number: one of its fields has the
    /// name of a date elsewhere in the contract.
    pub(super) fn undated(name: &'static str, device_id: Option<&str>, parameters: BTreeMap<String, String>) -> Self {
        let decode = move |message: &str, key: TrailObservationPayloadKey| {
            let envelope: Envelope<V> = serde_json::from_str(message).map_err(|_| decoding_error(name))?;
            match key {
                TrailObservationPayloadKey::Value => envelope.value,
                TrailObservationPayloadKey::Event => envelope.event,
            }
            .ok_or_else(|| decoding_error(name))
        };
        Self { name, device_id: device_id.map(str::to_owned), parameters, decode: Arc::new(decode) }
    }
}

impl TrailObservationTopic<Box<serde_json::value::RawValue>> {
    /// A topic whose payload is passed on as the daemon wrote it.
    pub fn raw(name: &'static str, device_id: Option<&str>, parameters: BTreeMap<String, String>) -> Self {
        let decode = move |message: &str, key: TrailObservationPayloadKey| {
            let envelope: Envelope<Box<serde_json::value::RawValue>> =
                serde_json::from_str(message).map_err(|_| decoding_error(name))?;
            match key {
                TrailObservationPayloadKey::Value => envelope.value,
                TrailObservationPayloadKey::Event => envelope.event,
            }
            .ok_or_else(|| decoding_error(name))
        };
        Self { name, device_id: device_id.map(str::to_owned), parameters, decode: Arc::new(decode) }
    }
}

/// A message or payload that is not what the channel promises, naming where.
pub(super) fn decoding_error(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon sent an invalid observation event.")
        .detail("field", field)
}

/// One element of an observation stream.
#[derive(Debug, Clone, PartialEq)]
pub enum TrailObserved<V> {
    /// State topic: the snapshot and every change.
    Value { value: V, revision: u64 },
    /// Flow topic: one event, in order.
    Event { value: V, offset: u64 },
    /// Flow topic: `count` events were dropped for this subscriber (it read too slowly).
    Dropped { count: u64 },
    /// Flow topic: the history gap could not be replayed; the caller reloads what it needs.
    Resynchronized,
    /// The connection was lost and is being re-established; the last value may be old.
    Stale(TrailClientError),
    /// After `Stale`: the connection is back and the last value is still the current one (the
    /// resubscribe answered `unchanged`).
    Current,
}

impl<V> TrailObserved<V> {
    /// The carried value of `Value` and `Event`; `None` for every other element.
    pub fn value(&self) -> Option<&V> {
        match self {
            Self::Value { value, .. } | Self::Event { value, .. } => Some(value),
            Self::Dropped { .. } | Self::Resynchronized | Self::Stale(_) | Self::Current => None,
        }
    }
}
