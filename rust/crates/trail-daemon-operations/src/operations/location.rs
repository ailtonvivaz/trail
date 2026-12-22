//! Simulated location, saved places and road trips.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonLocationTripControl;
use trail_location::{
    LocationCoordinates, LocationPlace, LocationTravelMode, LocationTripDestination, SavedLocationPlace,
};
use uuid::Uuid;

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

const DEFAULT_SEARCH_LIMIT: i64 = 5;

operations! {
    "setLocation" => set,
    "clearLocation" => clear,
    "getCurrentLocation" => current,
    "searchLocationPlaces" => search,
    "getLocationPlaces" => places,
    "upsertLocationPlace" => upsert,
    "deleteLocationPlace" => delete,
    "setLocationPlacePinned" => pin,
    "startLocationTrip" => start_trip,
    "getLocationTrip" => trip,
    "controlLocationTrip" => control_trip,
}

async fn set(call: Call) -> OperationResult {
    let request: api::SetLocationRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let coordinates = LocationCoordinates::new(request.latitude, request.longitude)?;
    let place = request.place.as_ref().map(trip_place).transpose()?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.location.set")?;
    let result = call.application().set_location(&device_id, coordinates, place, &owner).await?;
    OperationReply::json(&trail_wire::location_mutation(&result, call.correlation_id(), call.version())?)
}

async fn clear(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.location.clear")
        .await?;
    let result = call.application().clear_location(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::location_mutation(&result, call.correlation_id(), call.version())?)
}

async fn current(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(
            &request.device_id,
            request.client_kind,
            &request.client_instance_id,
            "tools.location.current",
        )
        .await?;
    let result = call.application().current_location(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::location_readback(&result, call.correlation_id(), call.version())?)
}

async fn search(call: Call) -> OperationResult {
    let request: api::LocationSearchRequest = call.body()?;
    let device_id = match &request.device_id {
        Some(selector) => Some(call.device(selector).await?),
        None => None,
    };
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.location.search")?;
    let limit = request.limit.unwrap_or(DEFAULT_SEARCH_LIMIT);
    let places = call.application().search_location_places(&request.query, device_id.as_ref(), limit, &owner).await?;
    OperationReply::json(&trail_wire::location_search(&places, call.correlation_id(), call.version()))
}

async fn places(call: Call) -> OperationResult {
    let places = call.application().location_places()?;
    OperationReply::json(&trail_wire::location_places(&places, call.correlation_id(), call.version()))
}

async fn upsert(call: Call) -> OperationResult {
    let request: api::LocationPlaceMutationRequest = call.body()?;
    let place = saved_place(&request)?;
    let places = call.application().upsert_location_place(place)?;
    OperationReply::json(&trail_wire::location_places(&places, call.correlation_id(), call.version()))
}

async fn delete(call: Call) -> OperationResult {
    let request: api::LocationPlaceDeleteRequest = call.body()?;
    let places = call.application().delete_location_place(uuid(&request.id)?)?;
    OperationReply::json(&trail_wire::location_places(&places, call.correlation_id(), call.version()))
}

async fn pin(call: Call) -> OperationResult {
    let request: api::LocationPlacePinRequest = call.body()?;
    let places = call.application().set_location_place_pinned(uuid(&request.id)?, request.pinned)?;
    OperationReply::json(&trail_wire::location_places(&places, call.correlation_id(), call.version()))
}

async fn start_trip(call: Call) -> OperationResult {
    let request: api::LocationTripStartRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let destination = destination(&request.destination)?;
    let mode = travel_mode(request.mode);
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.location.playback")?;
    let status = call.application().start_location_trip(&device_id, destination, mode, &owner).await?;
    OperationReply::json(&trail_wire::location_trip(&device_id, &status, call.correlation_id(), call.version())?)
}

async fn trip(call: Call) -> OperationResult {
    let request: api::ToolOperationRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let status = call.application().location_trip(&device_id).await?;
    OperationReply::json(&trail_wire::location_trip(&device_id, &status, call.correlation_id(), call.version())?)
}

async fn control_trip(call: Call) -> OperationResult {
    let request: api::LocationTripControlRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let control = match request.action {
        api::LocationTripControlAction::Pause => DaemonLocationTripControl::Pause,
        api::LocationTripControlAction::Resume => DaemonLocationTripControl::Resume,
        api::LocationTripControlAction::Configure => {
            let mode = request.mode.map(travel_mode).ok_or_else(|| {
                TrailError::new(TrailErrorCode::InvalidArgument, "A travel mode (walk, run, bike or car) is required.")
                    .detail("field", "mode")
            })?;
            DaemonLocationTripControl::Configure { mode }
        }
        api::LocationTripControlAction::Stop => DaemonLocationTripControl::Stop,
    };
    let status = call.application().control_location_trip(&device_id, control).await?;
    OperationReply::json(&trail_wire::location_trip(&device_id, &status, call.correlation_id(), call.version())?)
}

fn travel_mode(mode: api::LocationTravelMode) -> LocationTravelMode {
    match mode {
        api::LocationTravelMode::Walk => LocationTravelMode::Walk,
        api::LocationTravelMode::Run => LocationTravelMode::Run,
        api::LocationTravelMode::Bike => LocationTravelMode::Bike,
        api::LocationTravelMode::Car => LocationTravelMode::Car,
    }
}

fn coordinates(source: &api::LocationCoordinates) -> TrailResult<LocationCoordinates> {
    LocationCoordinates::new(source.latitude, source.longitude)
}

/// A place a client sends (a picked result, a map point): invalid values are the caller's mistake,
/// not a daemon failure.
fn trip_place(source: &api::LocationPlace) -> TrailResult<LocationPlace> {
    LocationPlace::new(
        &source.name,
        source.detail.as_deref(),
        coordinates(&source.coordinates)?,
        source.place_id.as_deref(),
    )
    .map_err(|error| {
        TrailError::new(TrailErrorCode::InvalidArgument, error.to_string()).detail("reason", "location_place_invalid")
    })
}

fn saved_place(source: &api::SavedLocationPlace) -> Result<SavedLocationPlace, OperationFailure> {
    let date = |text: &str| trail_diagnostics::dates::parse(text).ok_or(OperationFailure::RequestMismatch);
    let (last_used_at, created_at, updated_at) =
        (date(&source.last_used_at)?, date(&source.created_at)?, date(&source.updated_at)?);
    let place = SavedLocationPlace::new(
        uuid(&source.id)?,
        &source.name,
        source.detail.as_deref(),
        coordinates(&source.coordinates)?,
        source.place_id.as_deref(),
        source.pinned,
        last_used_at.into(),
        created_at.into(),
        updated_at.into(),
    );
    // A stored place that breaks its own rules answers as an unexpected failure.
    Ok(place.map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "The daemon could not complete the operation.")
            .cause(TrailErrorCode::Internal)
    })?)
}

/// The hyphenated form only, the one Foundation reads.
fn uuid(value: &str) -> TrailResult<Uuid> {
    Uuid::try_parse(value).ok().filter(|_| value.len() == 36).ok_or_else(|| {
        TrailError::new(TrailErrorCode::InvalidArgument, "The identifier must be a UUID.").detail("field", "id")
    })
}

/// Exactly one of `place`, `coordinates`, `placeId` or `query`.
fn destination(source: &api::LocationTripDestination) -> TrailResult<LocationTripDestination> {
    let mut choices = Vec::new();
    if let Some(place) = &source.place {
        choices.push(LocationTripDestination::Place(trip_place(place)?));
    }
    if let Some(point) = &source.coordinates {
        choices.push(LocationTripDestination::Coordinates(coordinates(point)?));
    }
    if let Some(place_id) = &source.place_id {
        choices.push(LocationTripDestination::PlaceId(place_id.clone()));
    }
    if let Some(query) = &source.query {
        choices.push(LocationTripDestination::Query(query.clone()));
    }
    match (choices.pop(), choices.is_empty()) {
        (Some(destination), true) => Ok(destination),
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "A destination is exactly one of place, coordinates, placeId or query.",
        )
        .detail("field", "destination")),
    }
}
