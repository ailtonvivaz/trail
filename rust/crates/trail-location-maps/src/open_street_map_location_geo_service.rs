//! `LocationGeoService` over OpenStreetMap's public services: Nominatim for place search, address
//! lookup and ids, OSRM (FOSSGIS's routing.openstreetmap.de, car and foot profiles) for roads.
//! Their usage policies allow light personal use: at most one Nominatim request a second, an
//! identifying User-Agent, no bulk work. A search sends its text to that service. Place ids are
//! `osm:<N|W|R><id>`, Nominatim's own lookup key.

use std::sync::Arc;

use async_trait::async_trait;
use reqwest::Url;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use trail_location::{
    LocationCoordinates, LocationGeoError, LocationGeoService, LocationPlace, LocationRoadPath, LocationRoadTransport,
};
use trail_logging::{Area, LogValue, Logger};

use crate::map_http_client::{MapHttpClient, ReqwestMapHttpClient};
use crate::place_text::{address_line, coordinate_name};
use crate::request_gate::RequestGate;

static LOG: Logger = Logger::new(Area::Tools, "location-osm");

const DEFAULT_NOMINATIM: &str = "https://nominatim.openstreetmap.org";
const DEFAULT_ROUTING: &str = "https://routing.openstreetmap.de";
/// About 50 km around a point, in degrees.
const NEAR_DELTA: f64 = 0.45;

pub struct OpenStreetMapLocationGeoService {
    nominatim: String,
    routing: String,
    user_agent: String,
    client: Arc<dyn MapHttpClient>,
    gate: Arc<RequestGate>,
}

#[derive(Deserialize)]
struct NominatimPlace {
    osm_type: Option<String>,
    osm_id: Option<i64>,
    lat: Option<String>,
    lon: Option<String>,
    name: Option<String>,
    display_name: Option<String>,
}

#[derive(Deserialize)]
struct OsrmAnswer {
    code: String,
    routes: Option<Vec<OsrmRoute>>,
}

#[derive(Deserialize)]
struct OsrmRoute {
    distance: f64,
    geometry: OsrmGeometry,
}

#[derive(Deserialize)]
struct OsrmGeometry {
    coordinates: Vec<Vec<f64>>,
}

impl OpenStreetMapLocationGeoService {
    /// The public services over `client`, paced with every other such service of the process.
    pub fn new(user_agent: impl Into<String>, client: Arc<dyn MapHttpClient>) -> Self {
        Self {
            nominatim: DEFAULT_NOMINATIM.to_owned(),
            routing: DEFAULT_ROUTING.to_owned(),
            user_agent: user_agent.into(),
            client,
            gate: RequestGate::process(),
        }
    }

    /// [`Self::new`] over the network.
    pub fn live(user_agent: impl Into<String>) -> Result<Self, LocationGeoError> {
        let client = ReqwestMapHttpClient::new().map_err(|error| {
            LOG.debug("OpenStreetMap client unavailable", &[("error", LogValue::error(&error))]);
            unreachable_service()
        })?;
        Ok(Self::new(user_agent, Arc::new(client)))
    }

    pub fn with_endpoints(mut self, nominatim: impl Into<String>, routing: impl Into<String>) -> Self {
        self.nominatim = nominatim.into();
        self.routing = routing.into();
        self
    }

    pub fn with_request_gate(mut self, gate: Arc<RequestGate>) -> Self {
        self.gate = gate;
        self
    }

    async fn nominatim_request<Value: DeserializeOwned>(
        &self,
        endpoint: &str,
        items: &[(&str, &str)],
        operation: &'static str,
    ) -> Result<Value, LocationGeoError> {
        let url = endpoint_url(&self.nominatim, &[endpoint], items)
            .ok_or_else(|| unavailable("invalid search URL"))?;
        self.gate.wait().await;
        self.request(&url, operation, false).await
    }

    async fn request<Value: DeserializeOwned>(
        &self,
        url: &Url,
        operation: &'static str,
        accepts_client_error: bool,
    ) -> Result<Value, LocationGeoError> {
        let headers = [("User-Agent", self.user_agent.as_str()), ("Accept", "application/json")];
        let response = self.client.get(url.as_str(), &headers).await.map_err(|error| {
            LOG.debug(
                "OpenStreetMap request failed",
                &[("operation", LogValue::private(operation)), ("error", LogValue::error(&error))],
            );
            unreachable_service()
        })?;
        let status = response.status;
        if status == 429 {
            return Err(LocationGeoError::Throttled);
        }
        if !((200..300).contains(&status) || (accepts_client_error && status == 400)) {
            return Err(unavailable(format!("the map service answered HTTP {status}")));
        }
        serde_json::from_slice(&response.body).map_err(|error| {
            LOG.debug(
                "OpenStreetMap answer unreadable",
                &[("operation", LogValue::private(operation)), ("error", LogValue::error(&error))],
            );
            unavailable("the map service answered something Trail cannot read")
        })
    }
}

#[async_trait]
impl LocationGeoService for OpenStreetMapLocationGeoService {
    async fn search_places(
        &self,
        query: &str,
        near: Option<LocationCoordinates>,
        limit: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError> {
        let trimmed = query.trim();
        if trimmed.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let count = limit.min(40).to_string();
        let viewbox = near.map(|near| {
            format!(
                "{:?},{:?},{:?},{:?}",
                near.longitude - NEAR_DELTA,
                near.latitude + NEAR_DELTA,
                near.longitude + NEAR_DELTA,
                near.latitude - NEAR_DELTA
            )
        });
        let mut items = vec![("q", trimmed), ("format", "jsonv2"), ("limit", count.as_str())];
        if let Some(viewbox) = &viewbox {
            // A preference, not a filter.
            items.push(("viewbox", viewbox));
        }
        let results: Vec<NominatimPlace> = self.nominatim_request("search", &items, "search").await?;
        Ok(results.iter().take(limit).filter_map(place).collect())
    }

    async fn describe(&self, coordinates: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
        let latitude = format!("{:?}", coordinates.latitude);
        let longitude = format!("{:?}", coordinates.longitude);
        let items = [("lat", latitude.as_str()), ("lon", longitude.as_str()), ("format", "jsonv2")];
        let result: Option<NominatimPlace> = self.nominatim_request("reverse", &items, "describe").await?;
        let Some(result) = result.filter(|result| result.lat.is_some()) else {
            return Ok(None);
        };
        // The point asked about, not the address's own center.
        let name = name(&result).unwrap_or_else(|| coordinate_name(coordinates));
        match LocationPlace::new(&name, detail(&result).as_deref(), coordinates, None) {
            Ok(place) => Ok(Some(place)),
            Err(error) => {
                LOG.debug("Dropped a place the place contract rejected", &[("error", LogValue::error(&error))]);
                Ok(None)
            }
        }
    }

    async fn resolve(&self, place_id: &str) -> Result<LocationPlace, LocationGeoError> {
        let key = place_id.strip_prefix("osm:").filter(|key| key.len() > 1).ok_or(LocationGeoError::PlaceNotFound)?;
        let items = [("osm_ids", key), ("format", "jsonv2")];
        let results: Vec<NominatimPlace> = self.nominatim_request("lookup", &items, "resolve").await?;
        results.first().and_then(place).ok_or(LocationGeoError::PlaceNotFound)
    }

    async fn road_path(
        &self,
        origin: LocationCoordinates,
        destination: &LocationPlace,
        transport: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError> {
        let profile = match transport {
            LocationRoadTransport::Driving => "routed-car",
            LocationRoadTransport::Walking => "routed-foot",
        };
        let points = format!(
            "{:?},{:?};{:?},{:?}",
            origin.longitude,
            origin.latitude,
            destination.coordinates.longitude,
            destination.coordinates.latitude
        );
        let url = endpoint_url(
            &self.routing,
            &[profile, "route", "v1", "driving", &points],
            &[("overview", "full"), ("geometries", "geojson")],
        )
        .ok_or_else(|| unavailable("invalid routing URL"))?;
        // OSRM answers 400 with a JSON `code` (NoRoute, NoSegment) when there is no road.
        let answer: OsrmAnswer = self.request(&url, "directions", true).await?;
        let route = answer.routes.and_then(|routes| routes.into_iter().next());
        let Some(route) = route.filter(|_| answer.code == "Ok") else {
            if answer.code == "NoRoute" || answer.code == "NoSegment" {
                return Err(LocationGeoError::NoRoute);
            }
            return Err(unavailable(format!("routing answered {}", answer.code)));
        };
        let path: Vec<LocationCoordinates> = route
            .geometry
            .coordinates
            .iter()
            .filter_map(|pair| match pair.as_slice() {
                [longitude, latitude, ..] => LocationCoordinates::new(*latitude, *longitude).ok(),
                _ => None,
            })
            .collect();
        if path.len() < 2 {
            return Err(LocationGeoError::NoRoute);
        }
        Ok(LocationRoadPath { points: path, distance_meters: route.distance, transport })
    }
}

fn unavailable(reason: impl Into<String>) -> LocationGeoError {
    LocationGeoError::Unavailable { reason: reason.into() }
}

fn unreachable_service() -> LocationGeoError {
    unavailable("the map service could not be reached")
}

/// `base` with `segments` appended to its path and `items` as its query.
fn endpoint_url(base: &str, segments: &[&str], items: &[(&str, &str)]) -> Option<Url> {
    let mut url = match Url::parse(base) {
        Ok(url) => url,
        Err(error) => {
            LOG.debug("Invalid map service address", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    // Fails only for an address that cannot have a path.
    url.path_segments_mut().ok()?.pop_if_empty().extend(segments);
    url.query_pairs_mut().extend_pairs(items);
    Some(url)
}

fn place(item: &NominatimPlace) -> Option<LocationPlace> {
    let number = |value: &Option<String>| value.as_deref().and_then(|value| value.parse::<f64>().ok());
    let coordinates = number(&item.lat)
        .zip(number(&item.lon))
        .and_then(|(latitude, longitude)| LocationCoordinates::new(latitude, longitude).ok());
    let Some(coordinates) = coordinates else {
        LOG.debug("Dropped a place with invalid coordinates", &[]);
        return None;
    };
    let prefix = match item.osm_type.as_deref() {
        Some("node") => Some('N'),
        Some("way") => Some('W'),
        Some("relation") => Some('R'),
        _ => None,
    };
    let place_id = prefix.zip(item.osm_id).map(|(prefix, id)| format!("osm:{prefix}{id}"));
    let name = name(item).unwrap_or_else(|| coordinate_name(coordinates));
    match LocationPlace::new(&name, detail(item).as_deref(), coordinates, place_id.as_deref()) {
        Ok(place) => Some(place),
        Err(error) => {
            LOG.debug("Dropped a place the place contract rejected", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

fn address_parts(display_name: &str) -> impl Iterator<Item = &str> {
    display_name.split(',').filter(|part| !part.is_empty()).map(str::trim)
}

fn name(item: &NominatimPlace) -> Option<String> {
    if let Some(name) = item.name.as_deref().map(str::trim).filter(|name| !name.is_empty()) {
        return Some(name.to_owned());
    }
    item.display_name.as_deref().and_then(|display| address_parts(display).next()).map(str::to_owned)
}

/// The address without the name.
fn detail(item: &NominatimPlace) -> Option<String> {
    let mut parts: Vec<&str> = address_parts(item.display_name.as_deref()?).collect();
    if let Some(name) = name(item)
        && parts.first() == Some(&name.as_str())
    {
        parts.remove(0);
    }
    address_line(&parts)
}
