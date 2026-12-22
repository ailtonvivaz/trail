//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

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
            &[(
                "id",
                schema::described_string("Place ID (UUID), as listed by get_location places."),
            )],
            &["id"],
        ),
        annotations: support::mutating_annotations("Delete location place", true, true),
        output_schema: Some(schema::root_object(
            &[
                ("metadata", common::response_metadata()),
                ("places", places_schema()),
            ],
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
    schema::object(
        &[
            ("latitude", schema::number()),
            ("longitude", schema::number()),
        ],
        &["latitude", "longitude"],
    )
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
        &[
            "id",
            "name",
            "coordinates",
            "pinned",
            "lastUsedAt",
            "createdAt",
            "updatedAt",
        ],
    ))
}
