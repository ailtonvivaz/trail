//! The map services behind `trail_location::LocationGeoService`: MapKit on a Mac and
//! OpenStreetMap's public services anywhere else.

mod map_http_client;
mod open_street_map_location_geo_service;
mod place_text;
mod request_gate;

#[cfg(target_os = "macos")]
mod map_kit_location_geo_service;
#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod native;

pub use map_http_client::{MapHttpClient, MapHttpError, MapHttpResponse, ReqwestMapHttpClient};
#[cfg(target_os = "macos")]
pub use map_kit_location_geo_service::MapKitLocationGeoService;
pub use open_street_map_location_geo_service::OpenStreetMapLocationGeoService;
pub use request_gate::RequestGate;
