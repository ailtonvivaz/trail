//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{
    Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse, required,
};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_api as api;
use trail_client_models::{
    LocationAppliedState, LocationCoordinates, LocationPlace, LocationPlacesSnapshot, LocationTripDestination,
    LocationTripFailureReason, LocationTripPhase, LocationTripStatus,
};
use uuid::Uuid;

pub(crate) fn get_location() -> Tool {
    Tool {
        name: "get_location".into(),
        title: "Get location".into(),
        description: "Reads location on one device: current (its simulated location and the place titling it), places (recent and pinned places), trip (its trip: phase, remaining distance and time, destination) or search (find places by text, ranked near the device). Change it with set_location.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("current"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("limit", schema::integer_range(Some(1), Some(10))),("operation", schema::constant_string("search")),("query", schema::string())], &["operation","query"]),schema::object(&[("operation", schema::constant_string("places"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("trip"))], &["operation"])]),
        annotations: support::read_only_annotations("Get location"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("place", place_schema()),("sessionID", schema::string()),("state", json!({"oneOf": [schema::object(&[("set", schema::object(&[("coordinates", coordinates_schema()),("provenance", schema::enumeration(&values::<LocationAppliedProvenance>())),("revision", schema::integer_range(Some(0), None))], &["coordinates","provenance","revision"]))], &["set"]),schema::object(&[("cleared", schema::object(&[("provenance", schema::enumeration(&values::<LocationAppliedProvenance>())),("revision", schema::integer_range(Some(0), None))], &["provenance","revision"]))], &["cleared"])]}))], &["deviceID","sessionID","generation","state","metadata"]),schema::object(&[("metadata", common::response_metadata()),("places", places_schema())], &["places","metadata"]),schema::object(&[("currentCoordinates", coordinates_schema()),("currentSegmentIndex", schema::integer_range(Some(0), None)),("destination", place_schema()),("deviceId", schema::string()),("distanceMeters", schema::number_range(Some(0.0), None)),("effectiveSpeedMetersPerSecond", schema::number_range(Some(0.0), None)),("elapsedMilliseconds", schema::integer_range(Some(0), None)),("failureDescription", schema::string()),("failureReason", schema::enumeration(&values::<LocationTripFailureReason>())),("fractionCompleted", schema::number_range(Some(0.0), Some(1.0))),("metadata", common::response_metadata()),("mode", schema::enumeration(&values::<LocationTravelMode>())),("pathDistanceMeters", schema::number_range(Some(0.0), None)),("pathRevision", schema::integer_range(Some(0), None)),("phase", schema::enumeration(&["idle","routing","playing","paused","stopped","completed","failed"])),("remainingMeters", schema::number_range(Some(0.0), None)),("remainingSeconds", schema::number_range(Some(0.0), None))], &["deviceId","phase","elapsedMilliseconds","distanceMeters","pathDistanceMeters","remainingMeters","fractionCompleted","metadata"]),schema::object(&[("metadata", common::response_metadata()),("places", schema::array(place_schema()))], &["places","metadata"])])),
        meta: None,
    }
}

pub(crate) fn set_location() -> Tool {
    Tool {
        name: "set_location".into(),
        title: "Set location".into(),
        description: "Teleports one device to a point (set; add name, detail and placeId to title and remember the place) or clears (clear) its simulated location. Either ends a running trip. Read it with get_location.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("detail", schema::described_string("Address line.")),("deviceId", support::device_id_schema()),("latitude", schema::number()),("longitude", schema::number()),("name", schema::string()),("operation", schema::constant_string("set")),("placeId", schema::described_string("Map resolver id, as search returns it."))], &["operation","latitude","longitude"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("clear"))], &["operation"])]),
        annotations: support::mutating_annotations("Set location", false, true),
        output_schema: Some(schema::root_object(&[("coordinates", coordinates_schema()),("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("mutation", schema::enumeration(&["set","clear"])),("sessionID", schema::string())], &["deviceID","sessionID","generation","mutation","metadata"])),
        meta: None,
    }
}

pub(crate) fn save_location_place() -> Tool {
    Tool {
        name: "save_location_place".into(),
        title: "Save location place".into(),
        description: "Saves a place (name, latitude and longitude; detail and placeId optional) in the shared recent places; with an id it updates that place. pinned true or false pins or unpins it; alone with id it changes only the pin. Start a trip with control_location_trip.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"detail": schema::described_string("Address line."),"id": schema::described_string("Place to update (UUID). Omit to add a new place."),"latitude": schema::number(),"longitude": schema::number(),"name": schema::string(),"pinned": schema::boolean(),"placeId": schema::described_string("Map resolver id, as search returns it.")}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Save location place", false, false),
        output_schema: Some(schema::root_object(&[("metadata", common::response_metadata()),("places", places_schema())], &["places","metadata"])),
        meta: None,
    }
}

pub(crate) fn delete_location_place() -> Tool {
    Tool {
        name: "delete_location_place".into(),
        title: "Delete location place".into(),
        description: "Deletes a saved place by id from the shared recent places.".into(),
        input_schema: schema::root_object(
            &[("id", schema::described_string("Place ID (UUID), as listed by get_location places."))],
            &["id"],
        ),
        annotations: support::mutating_annotations("Delete location place", true, true),
        output_schema: Some(schema::root_object(
            &[("metadata", common::response_metadata()), ("places", places_schema())],
            &["places", "metadata"],
        )),
        meta: None,
    }
}

pub(crate) fn control_location_trip() -> Tool {
    Tool {
        name: "control_location_trip".into(),
        title: "Control location trip".into(),
        description: "Starts a trip to a destination (start: latitude and longitude, placeId, or query text; plus mode car, walk, run or bike), then pause, resume or stop it, or configure it (needs a mode and changes only the speed). Any client may control it; one trip per device. Read it with get_location.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("latitude", schema::number()),("longitude", schema::number()),("mode", schema::described_enumeration("How the device travels; walk, run and bike follow walking paths.", &values::<LocationTravelMode>())),("operation", schema::constant_string("start")),("placeId", schema::described_string("Map resolver id, as search returns it.")),("query", schema::described_string("Free text; the first hit near the device wins."))], &["operation","mode"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("pause"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("resume"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("stop"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("mode", schema::described_enumeration("How the device travels; walk, run and bike follow walking paths.", &values::<LocationTravelMode>())),("operation", schema::constant_string("configure"))], &["operation","mode"])]),
        annotations: support::mutating_annotations("Control location trip", false, false),
        output_schema: Some(schema::root_object(&[("currentCoordinates", coordinates_schema()),("currentSegmentIndex", schema::integer_range(Some(0), None)),("destination", place_schema()),("deviceId", schema::string()),("distanceMeters", schema::number_range(Some(0.0), None)),("effectiveSpeedMetersPerSecond", schema::number_range(Some(0.0), None)),("elapsedMilliseconds", schema::integer_range(Some(0), None)),("failureDescription", schema::string()),("failureReason", schema::enumeration(&values::<LocationTripFailureReason>())),("fractionCompleted", schema::number_range(Some(0.0), Some(1.0))),("metadata", common::response_metadata()),("mode", schema::enumeration(&values::<LocationTravelMode>())),("pathDistanceMeters", schema::number_range(Some(0.0), None)),("pathRevision", schema::integer_range(Some(0), None)),("phase", schema::enumeration(&["idle","routing","playing","paused","stopped","completed","failed"])),("remainingMeters", schema::number_range(Some(0.0), None)),("remainingSeconds", schema::number_range(Some(0.0), None))], &["deviceId","phase","elapsedMilliseconds","distanceMeters","pathDistanceMeters","remainingMeters","fractionCompleted","metadata"])),
        meta: None,
    }
}

fn place_schema() -> Value {
    schema::object(
        &[
            ("coordinates", coordinates_schema()),
            ("detail", schema::string()),
            ("name", schema::string()),
            ("placeId", schema::string()),
        ],
        &["name", "coordinates"],
    )
}

fn coordinates_schema() -> Value {
    schema::object(&[("latitude", schema::number()), ("longitude", schema::number())], &["latitude", "longitude"])
}

fn places_schema() -> Value {
    schema::array(schema::object(
        &[
            ("coordinates", coordinates_schema()),
            ("createdAt", schema::string()),
            ("detail", schema::string()),
            ("id", schema::string()),
            ("lastUsedAt", schema::string()),
            ("name", schema::string()),
            ("pinned", schema::boolean()),
            ("placeId", schema::string()),
            ("updatedAt", schema::string()),
        ],
        &["id", "name", "coordinates", "pinned", "lastUsedAt", "createdAt", "updatedAt"],
    ))
}

pub(super) fn bind(handlers: &mut Handlers) {
    // A tool with one operation does not publish it, so naming it is an unknown argument.
    let save = ToolSplit::of(&["save_place"]).without(&["operation"]);
    let delete = ToolSplit::of(&["delete_place"]).without(&["operation"]);
    let trip = ToolSplit::of(&["start", "pause", "resume", "stop", "configure"]);
    handlers.split("get_location", ToolSplit::of(&["current", "places", "trip", "search"]), run);
    handlers.split("set_location", ToolSplit::of(&["set", "clear"]), run);
    handlers.split("save_location_place", save, run);
    handlers.split("delete_location_place", delete, run);
    handlers.split("control_location_trip", trip, run);
}

#[derive(Clone, Copy)]
enum Operation {
    Current,
    Set,
    Clear,
    Places,
    Search,
    Trip,
    SavePlace,
    DeletePlace,
    Start,
    Control(api::LocationTripControlAction),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    latitude: Option<f64>,
    longitude: Option<f64>,
    id: Option<String>,
    name: Option<String>,
    detail: Option<String>,
    place_id: Option<String>,
    pinned: Option<bool>,
    query: Option<String>,
    limit: Option<i64>,
    mode: Option<api::LocationTravelMode>,
}

impl Arguments {
    fn coordinates(&self) -> Result<LocationCoordinates, ToolFailure> {
        let latitude = required(self.latitude, "latitude")?;
        Ok(LocationCoordinates::new(latitude, required(self.longitude, "longitude")?)?)
    }

    fn identifier(&self) -> Result<Option<Uuid>, ToolFailure> {
        match &self.id {
            None => Ok(None),
            Some(id) => match Uuid::try_parse(id) {
                Ok(id) => Ok(Some(id)),
                Err(_) => refuse(format!("{id} is not a place ID.")),
            },
        }
    }

    fn destination(&self) -> Result<LocationTripDestination, ToolFailure> {
        let point = self.latitude.is_some() || self.longitude.is_some();
        match (point, &self.place_id, &self.query) {
            (true, None, None) => Ok(LocationTripDestination::Coordinates(self.coordinates()?)),
            (false, Some(place), None) => Ok(LocationTripDestination::PlaceId(place.clone())),
            (false, None, Some(query)) => Ok(LocationTripDestination::Query(query.clone())),
            _ => refuse("Give exactly one destination: latitude and longitude, placeId, or query."),
        }
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    use api::LocationTripControlAction as Control;
    let (operation, keys) = operation(
        &arguments,
        &[
            ("current", Operation::Current, &["deviceId"]),
            ("set", Operation::Set, &["deviceId", "latitude", "longitude", "name", "detail", "placeId"]),
            ("clear", Operation::Clear, &["deviceId"]),
            ("places", Operation::Places, &[]),
            ("search", Operation::Search, &["deviceId", "query", "limit"]),
            ("trip", Operation::Trip, &["deviceId"]),
            (
                "save_place",
                Operation::SavePlace,
                &["id", "name", "detail", "latitude", "longitude", "placeId", "pinned"],
            ),
            ("delete_place", Operation::DeletePlace, &["id"]),
            ("start", Operation::Start, &["deviceId", "latitude", "longitude", "placeId", "query", "mode"]),
            ("pause", Operation::Control(Control::Pause), &["deviceId"]),
            ("resume", Operation::Control(Control::Resume), &["deviceId"]),
            ("stop", Operation::Control(Control::Stop), &["deviceId"]),
            ("configure", Operation::Control(Control::Configure), &["deviceId", "mode"]),
        ],
        "Location operation must be one of: current, set, clear, places, search, trip, save_place, delete_place, start, pause, resume, stop, configure.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let client = &context.client;
    let device = || context.device(arguments.device_id.as_deref());
    match operation {
        Operation::Set => set(&context, &arguments).await,
        Operation::Clear => answer("Location cleared.", &client.clear_location(&device()?).await?),
        Operation::Current => {
            let result = client.current_location(&device()?).await?;
            let text = match &result.state {
                LocationAppliedState::Set { coordinates, .. } => {
                    let name = result.place.as_ref().map(|place| format!("{} ", place.name)).unwrap_or_default();
                    format!("Location is {name}({:?},{:?}).", coordinates.latitude, coordinates.longitude)
                }
                LocationAppliedState::Cleared { .. } => "Location is not set.".to_owned(),
            };
            answer(&text, &result)
        }
        Operation::Search => {
            let query = required(arguments.query.as_deref(), "query")?;
            let device = if arguments.device_id.is_some() { Some(device()?) } else { None };
            let result = client.search_location_places(query, device.as_deref(), arguments.limit).await?;
            let names: Vec<&str> = result.places.iter().map(|place| place.name.as_str()).collect();
            let text = if names.is_empty() {
                format!("No places found for {query}.")
            } else {
                format!("Found {}: {}.", names.len(), names.join("; "))
            };
            answer(&text, &result)
        }
        Operation::Places => told_places("Read the recent places.", &client.location_places().await?),
        Operation::SavePlace => save(&context, &arguments).await,
        Operation::DeletePlace => {
            let id = required(arguments.identifier()?, "id")?;
            told_places("Place deleted.", &client.delete_location_place(id).await?)
        }
        Operation::Start => {
            let device = device()?;
            let destination = arguments.destination()?;
            let mode = required(arguments.mode, "mode")?;
            told_trip(&client.start_location_trip(&device, &destination, mode).await?)
        }
        Operation::Trip => told_trip(&client.location_trip(&device()?).await?),
        Operation::Control(action) => {
            let device = device()?;
            let mode = match action {
                Control::Configure => Some(required(arguments.mode, "mode")?),
                _ => arguments.mode,
            };
            told_trip(&client.control_location_trip(&device, action, mode).await?)
        }
    }
}

async fn set(context: &ToolContext, arguments: &Arguments) -> ToolAnswer {
    let latitude = required(arguments.latitude, "latitude")?;
    let longitude = required(arguments.longitude, "longitude")?;
    let place = match &arguments.name {
        Some(name) => Some(LocationPlace {
            name: name.clone(),
            detail: arguments.detail.clone(),
            coordinates: arguments.coordinates()?,
            place_id: arguments.place_id.clone(),
        }),
        None if arguments.detail.is_some() || arguments.place_id.is_some() => {
            return refuse("detail and placeId need a name.");
        }
        None => None,
    };
    let device = context.device(arguments.device_id.as_deref())?;
    let result = context.client.set_location(&device, latitude, longitude, place.as_ref()).await?;
    let text = match &place {
        Some(place) => format!("Location set to {}.", place.name),
        None => "Location set.".to_owned(),
    };
    answer(&text, &result)
}

async fn save(context: &ToolContext, arguments: &Arguments) -> ToolAnswer {
    let id = arguments.identifier()?;
    let only_pins = arguments.name.is_none()
        && arguments.latitude.is_none()
        && arguments.longitude.is_none()
        && arguments.detail.is_none()
        && arguments.place_id.is_none();
    if let (Some(id), Some(pinned), true) = (id, arguments.pinned, only_pins) {
        let snapshot = context.client.set_location_place_pinned(id, pinned).await?;
        return told_places(if pinned { "Place pinned." } else { "Place unpinned." }, &snapshot);
    }
    let name = required(arguments.name.as_deref(), "name")?;
    let snapshot = context
        .client
        .save_location_place(
            id,
            name,
            arguments.detail.as_deref(),
            arguments.coordinates()?,
            arguments.place_id.as_deref(),
            arguments.pinned,
        )
        .await?;
    told_places("Place saved.", &snapshot)
}

fn told_places(text: &str, library: &LocationPlacesSnapshot) -> ToolAnswer {
    answer(&format!("{text} {} places.", library.places.len()), library)
}

fn told_trip(status: &LocationTripStatus) -> ToolAnswer {
    answer(&trip_text(status), status)
}

fn trip_text(status: &LocationTripStatus) -> String {
    let target = status.destination.as_ref().map_or("the destination", |place| place.name.as_str());
    match status.phase {
        LocationTripPhase::Routing => format!("Planning the way to {target}."),
        LocationTripPhase::Playing | LocationTripPhase::Paused => {
            let kilometers = (status.remaining_meters / 100.0).round() / 10.0;
            let mut text = format!("On the way to {target}: {kilometers:?} km");
            if let Some(seconds) = status.remaining_seconds {
                text += &format!(", ETA {:.0} min", (seconds / 60.0).ceil());
            }
            text + if status.phase == LocationTripPhase::Paused { " (paused)." } else { "." }
        }
        LocationTripPhase::Completed => format!("Arrived at {target}."),
        LocationTripPhase::Failed => match status.failure_reason {
            Some(LocationTripFailureReason::NoRoute) => "Couldn't find a way there.".to_owned(),
            Some(LocationTripFailureReason::PlaceNotFound) => "Couldn't find that place.".to_owned(),
            Some(LocationTripFailureReason::OriginUnknown) => "The device has no position to start from.".to_owned(),
            _ => status.failure_description.clone().unwrap_or_else(|| "The trip failed.".to_owned()),
        },
        LocationTripPhase::Idle | LocationTripPhase::Stopped => format!("Trip is {}.", status.phase.as_str()),
    }
}
