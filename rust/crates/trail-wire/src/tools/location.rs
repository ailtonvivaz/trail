//! Simulated location: mutations, readback, saved places, trips and searches.

use trail_api as api;
use trail_base::{DeviceId, TrailResult};
use trail_location::{
    LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationMutation,
    LocationMutationResult, LocationPlace, LocationPlacesSnapshot, LocationReadbackResult,
    LocationTravelMode, LocationTripFailureReason, LocationTripPhase, LocationTripStatus,
    SavedLocationPlace,
};

use crate::core::{exact_int, exact_int64, metadata, wire_date};

same_names!(fn mutation_wire(LocationMutation) -> api::LocationMutation { Set, Clear });
same_names!(fn provenance_wire(LocationAppliedProvenance) -> api::LocationAppliedProvenance {
    Direct, Trip,
});
same_names!(fn travel_mode(LocationTravelMode) -> api::LocationTravelMode { Walk, Run, Bike, Car });
same_names!(fn failure_reason(LocationTripFailureReason) -> api::LocationTripFailureReason {
    NoRoute, PlaceNotFound, OriginUnknown, GeoUnavailable, Device,
});
same_names!(fn trip_phase(LocationTripPhase) -> api::LocationTripPhase {
    Idle, Routing, Playing, Paused, Stopped, Completed, Failed,
});

pub fn location_mutation(
    source: &LocationMutationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::LocationMutationResponse> {
    Ok(api::LocationMutationResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        mutation: mutation_wire(source.mutation),
        latitude: source.coordinates.map(|value| value.latitude),
        longitude: source.coordinates.map(|value| value.longitude),
        metadata: metadata(correlation_id, version),
    })
}

pub fn location_readback(
    source: &LocationReadbackResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::LocationReadbackResponse> {
    let (state, provenance, revision, coordinates, place) = match &source.state {
        LocationAppliedState::Set {
            coordinates,
            provenance,
            revision,
            place,
        } => (
            api::LocationAppliedState::Set,
            *provenance,
            *revision,
            Some(*coordinates),
            place.as_ref(),
        ),
        LocationAppliedState::Cleared {
            provenance,
            revision,
        } => (
            api::LocationAppliedState::Cleared,
            *provenance,
            *revision,
            None,
            None,
        ),
    };
    Ok(api::LocationReadbackResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        state,
        provenance: provenance_wire(provenance),
        revision: exact_int64(revision, "location.revision")?,
        latitude: coordinates.map(|value| value.latitude),
        longitude: coordinates.map(|value| value.longitude),
        place: place.map(location_place),
        metadata: metadata(correlation_id, version),
    })
}

pub fn location_places(
    source: &LocationPlacesSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::LocationPlacesResponse {
    api::LocationPlacesResponse {
        // The recents order (pinned first, then last use): the list clients show as it is.
        places: source.recents().iter().map(saved_location_place).collect(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn location_trip(
    device_id: &DeviceId,
    source: &LocationTripStatus,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::LocationTripStatusResponse> {
    Ok(api::LocationTripStatusResponse {
        device_id: device_id.as_str().to_owned(),
        phase: trip_phase(source.phase),
        current_segment_index: source
            .current_segment_index
            .map(|index| exact_int(index as u64, "currentSegmentIndex"))
            .transpose()?,
        current_coordinates: source.current_coordinates.map(location_coordinates),
        elapsed_milliseconds: exact_int64(source.elapsed_milliseconds, "elapsedMilliseconds")?,
        distance_meters: source.distance_meters,
        path_distance_meters: source.path_distance_meters,
        remaining_meters: source.remaining_meters,
        remaining_seconds: source.remaining_seconds,
        fraction_completed: source.fraction_completed(),
        mode: source.mode.map(travel_mode),
        effective_speed_meters_per_second: source.effective_speed_meters_per_second,
        destination: source.destination.as_ref().map(location_place),
        path_revision: source
            .path_revision
            .map(|revision| exact_int64(revision, "pathRevision"))
            .transpose()?,
        failure_reason: source.failure_reason.map(failure_reason),
        failure_description: source.failure_description.clone(),
        metadata: metadata(correlation_id, version),
    })
}

/// The path a trip follows, as published at `path_revision`.
pub fn location_trip_path(
    device_id: &DeviceId,
    path_revision: u64,
    points: &[LocationCoordinates],
    destination: Option<&LocationPlace>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::LocationTripPathResponse> {
    Ok(api::LocationTripPathResponse {
        device_id: device_id.as_str().to_owned(),
        path_revision: exact_int64(path_revision, "pathRevision")?,
        points: points.iter().copied().map(location_coordinates).collect(),
        destination: destination.map(location_place),
        metadata: metadata(correlation_id, version),
    })
}

pub fn location_search(
    source: &[LocationPlace],
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::LocationSearchResponse {
    api::LocationSearchResponse {
        places: source.iter().map(location_place).collect(),
        metadata: metadata(correlation_id, version),
    }
}

fn location_coordinates(source: LocationCoordinates) -> api::LocationCoordinates {
    api::LocationCoordinates {
        latitude: source.latitude,
        longitude: source.longitude,
    }
}

fn saved_location_place(source: &SavedLocationPlace) -> api::SavedLocationPlace {
    api::SavedLocationPlace {
        // Foundation writes a UUID in upper case.
        id: source.id.to_string().to_uppercase(),
        name: source.name.clone(),
        detail: source.detail.clone(),
        coordinates: location_coordinates(source.coordinates),
        place_id: source.place_id.clone(),
        pinned: source.pinned,
        last_used_at: wire_date(source.last_used_at),
        created_at: wire_date(source.created_at),
        updated_at: wire_date(source.updated_at),
    }
}

fn location_place(source: &LocationPlace) -> api::LocationPlace {
    api::LocationPlace {
        name: source.name.clone(),
        detail: source.detail.clone(),
        coordinates: location_coordinates(source.coordinates),
        place_id: source.place_id.clone(),
    }
}
