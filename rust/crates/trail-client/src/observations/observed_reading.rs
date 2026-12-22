//! What a per-device state topic carries: the reading, or why there is none right now.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde::de::DeserializeOwned;

use super::topic::{TrailObservationTopic, decoding_error};
use crate::{TrailClientError, TrailClientResult};

/// An unavailable reading (device off, no Session yet, capability missing) is not the end of the
/// observation: the next reading arrives on the same stream.
#[derive(Debug, Clone, PartialEq)]
pub enum TrailObservedReading<V> {
    Available(V),
    Unavailable(TrailClientError),
}

impl<V> TrailObservedReading<V> {
    pub fn value(&self) -> Option<&V> {
        match self {
            Self::Available(value) => Some(value),
            Self::Unavailable(_) => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum State {
    Available,
    Unavailable,
}

/// Wire shape of a reading: `{"state":"available","data":…}` or `{"state":"unavailable","error":…}`.
#[derive(Deserialize)]
pub(super) struct ReadingWire<P> {
    state: State,
    data: Option<P>,
    error: Option<trail_api::TrailError>,
}

impl<P> ReadingWire<P> {
    /// `topic` names the message in the error of a reading without its member.
    pub(super) fn read(self, topic: &str) -> TrailClientResult<TrailObservedReading<P>> {
        match self.state {
            State::Available => self.data.map(TrailObservedReading::Available).ok_or_else(|| decoding_error(topic)),
            State::Unavailable => self
                .error
                .map(|error| TrailObservedReading::Unavailable(error.into()))
                .ok_or_else(|| decoding_error(topic)),
        }
    }
}

impl<R: DeserializeOwned + 'static> TrailObservationTopic<TrailObservedReading<R>> {
    /// A per-device state topic whose payload is a reading of the wire type `R`.
    pub(super) fn reading(name: &'static str, device_id: &str, parameters: BTreeMap<String, String>) -> Self {
        Self::mapped(name, Some(device_id), parameters, move |wire: ReadingWire<R>| wire.read(name))
    }
}
