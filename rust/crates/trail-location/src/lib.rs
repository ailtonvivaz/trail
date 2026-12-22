//! Simulated location: the state Trail applied to each device and its persistence, saved and recent
//! places, road trips and the contract of the map service that resolves places and roads.

#![forbid(unsafe_code)]

mod json_file;
mod location_applied_state_store;
mod location_geo_service;
mod location_models;
mod location_path_simplifier;
mod location_persisted_state_store;
mod location_place;
mod location_places_models;
mod location_places_store;
mod location_tool_provider;
mod location_trip_path;
mod location_trip_planner;
mod location_trip_player;

pub use location_applied_state_store::{
    LocationAppliedStateStore, LocationSessionKey, LocationStateTrackingLifecycleSink, TrackedState,
};
pub use location_geo_service::{LocationGeoError, LocationGeoService, LocationRoadPath, LocationRoadTransport};
pub use location_models::{
    LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationMutation,
    LocationMutationResult, LocationReadbackResult,
};
pub use location_path_simplifier::LocationPathSimplifier;
pub use location_persisted_state_store::{LocationPersistedEntry, LocationPersistedStateStore};
pub use location_place::LocationPlace;
pub use location_places_models::{
    LocationGeometry, LocationPlacesError, LocationPlacesLimits, LocationPlacesSnapshot,
    LocationTravelMode, SavedLocationPlace,
};
pub use location_places_store::LocationPlacesStore;
pub use location_tool_provider::{
    LocationSessionAccess, LocationToolProvider, LocationTools, location_provider_missing,
};
pub use location_trip_path::LocationTripPath;
pub use location_trip_planner::{LocationTripDestination, LocationTripPlanError, LocationTripPlanner};
pub use location_trip_player::{
    LocationTripFailureReason, LocationTripPhase, LocationTripPlayer, LocationTripPlayerError,
    LocationTripPositionSink, LocationTripStartError, LocationTripStatus,
};
