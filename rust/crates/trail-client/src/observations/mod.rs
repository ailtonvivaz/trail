//! The observation channel (`GET /v0/observations`): one WebSocket per client that multiplexes every
//! topic the client watches, reconnects on its own and resumes from each subscription's cursor.

mod client_observe;
mod live_connection;
mod location_trip_observation_bridge;
mod mailbox;
mod observed_reading;
mod socket;
mod topic;
mod topics;

#[cfg(test)]
mod tests;

pub(crate) use client_observe::LiveConnectionStore;
pub use live_connection::{
    ObservationConnector, ObservationOpening, TrailLiveConnection, TrailObservationStream,
};
pub use location_trip_observation_bridge::{LocationTripFollow, LocationTripObservationBridge, LocationTripOpened};
pub use observed_reading::TrailObservedReading;
pub use socket::{ObservationSocket, ObservationSocketFactory, ObservationSocketMessage, SystemObservationSocketFactory};
pub use topic::{TrailObservationPayloadKey, TrailObservationTopic, TrailObserved};
pub use topics::ScreenGate;
