//! MapKit and Core Location requests, and their answers as core values.

// `CLGeocoder` and `MKPlacemark` are deprecated from macOS 26; their replacements need it at
// run time and report addresses in another shape.
#![allow(deprecated)]

use std::ptr::NonNull;

use block2::RcBlock;
use objc2::AllocAnyThread;
use objc2::rc::Retained;
use objc2_core_location::{
    CLGeocoder, CLLocation, CLLocationCoordinate2D, CLPlacemark, kCLErrorDomain,
};
use objc2_foundation::{NSArray, NSError, NSRange, NSString};
use objc2_map_kit::{
    MKAnnotation, MKCoordinateRegion, MKDirections, MKDirectionsRequest, MKDirectionsResponse,
    MKDirectionsTransportType, MKErrorDomain, MKLocalSearch, MKLocalSearchRequest, MKLocalSearchResponse, MKMapItem,
    MKMapItemIdentifier, MKMapItemRequest, MKPlacemark,
};
use trail_ios_toolchain::native::pooled;
use trail_location::{
    LocationCoordinates, LocationGeoError, LocationPlace, LocationRoadPath, LocationRoadTransport,
};
use trail_logging::LogValue;

use super::main_queue::{self, Cancel};
use crate::map_kit_location_geo_service::{ErrorFramework, LOG, mapped};
use crate::place_text::{address_line, coordinate_name};

const SEARCH_SPAN_METERS: f64 = 50_000.0;

pub(crate) async fn search(
    query: String,
    near: Option<LocationCoordinates>,
    limit: usize,
) -> Result<Vec<LocationPlace>, LocationGeoError> {
    main_queue::call(move |completion| {
        // SAFETY: a new request, configured on this thread before the search copies it.
        let request = unsafe { MKLocalSearchRequest::new() };
        // SAFETY: as above.
        unsafe { request.setNaturalLanguageQuery(Some(&NSString::from_str(&query))) };
        if let Some(near) = near {
            // SAFETY: a plain C function over values.
            let region = unsafe {
                MKCoordinateRegion::with_distance(coordinate(near), SEARCH_SPAN_METERS, SEARCH_SPAN_METERS)
            };
            // SAFETY: as for the query.
            unsafe { request.setRegion(region) };
        }
        // SAFETY: the designated initializer with a live request.
        let search = unsafe { MKLocalSearch::initWithRequest(MKLocalSearch::alloc(), &request) };
        let handler = RcBlock::new(move |response: *mut MKLocalSearchResponse, error: *mut NSError| {
            pooled(|| {
                // SAFETY: MapKit passes a valid response or null, for the length of the call.
                completion.finish(match unsafe { response.as_ref() } {
                    Some(response) => {
                        // SAFETY: a property read of a live response.
                        let items = unsafe { response.mapItems() };
                        Ok(items.iter().take(limit).filter_map(|item| place(&item)).collect())
                    }
                    None => Err(failure(error, "search")),
                });
            });
        });
        // SAFETY: MapKit copies the block and calls it on the main queue.
        unsafe { search.startWithCompletionHandler(RcBlock::as_ptr(&handler)) };
        // SAFETY: `cancel` on the object that started the request, from the main queue.
        Some(Box::new(move || unsafe { search.cancel() }) as Cancel)
    })
    .await
}

pub(crate) async fn describe(coordinates: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
    main_queue::call(move |completion| {
        // SAFETY: the designated initializer over two numbers.
        let location = unsafe {
            CLLocation::initWithLatitude_longitude(CLLocation::alloc(), coordinates.latitude, coordinates.longitude)
        };
        // SAFETY: a new geocoder, used for this one request.
        let geocoder = unsafe { CLGeocoder::new() };
        let handler = RcBlock::new(move |placemarks: *mut NSArray<CLPlacemark>, error: *mut NSError| {
            pooled(|| {
                // SAFETY: Core Location passes a valid array or null, for the length of the call.
                completion.finish(match unsafe { placemarks.as_ref() } {
                    Some(placemarks) => Ok(placemarks
                        .firstObject()
                        .and_then(|placemark| described(&placemark, coordinates))),
                    None => Err(failure(error, "describe")),
                });
            });
        });
        // SAFETY: a live location, and a block Core Location copies and calls on the main queue.
        unsafe {
            geocoder.reverseGeocodeLocation_completionHandler(&location, RcBlock::as_ptr(&handler));
        }
        // SAFETY: `cancelGeocode` on the geocoder that started the request, from the main queue.
        let cancel: Cancel = Box::new(move || unsafe { geocoder.cancelGeocode() });
        Some(cancel)
    })
    .await
}

pub(crate) async fn resolve(place_id: String) -> Result<LocationPlace, LocationGeoError> {
    main_queue::call(move |completion| {
        // SAFETY: the initializer takes any string and answers nothing for one it does not read.
        let identifier = unsafe {
            MKMapItemIdentifier::initWithIdentifierString(
                MKMapItemIdentifier::alloc(),
                &NSString::from_str(&place_id),
            )
        };
        let Some(identifier) = identifier else {
            completion.finish(Err(LocationGeoError::PlaceNotFound));
            return None;
        };
        // SAFETY: the designated initializer with a live identifier.
        let request =
            unsafe { MKMapItemRequest::initWithMapItemIdentifier(MKMapItemRequest::alloc(), &identifier) };
        let handler = RcBlock::new(move |item: *mut MKMapItem, error: *mut NSError| {
            pooled(|| {
                // SAFETY: MapKit passes a valid map item or null, for the length of the call.
                completion.finish(match unsafe { item.as_ref() } {
                    Some(item) => place(item).ok_or(LocationGeoError::PlaceNotFound),
                    None => Err(failure(error, "resolve")),
                });
            });
        });
        // SAFETY: MapKit copies the block and calls it on the main queue.
        unsafe { request.getMapItemWithCompletionHandler(&handler) };
        // SAFETY: `cancel` on the object that started the request, from the main queue.
        Some(Box::new(move || unsafe { request.cancel() }) as Cancel)
    })
    .await
}

pub(crate) async fn directions(
    origin: LocationCoordinates,
    destination: LocationCoordinates,
    transport: LocationRoadTransport,
) -> Result<LocationRoadPath, LocationGeoError> {
    main_queue::call(move |completion| {
        // SAFETY: a new request, configured on this thread before the directions copy it.
        let request = unsafe { MKDirectionsRequest::new() };
        let kind = match transport {
            LocationRoadTransport::Driving => MKDirectionsTransportType::Automobile,
            LocationRoadTransport::Walking => MKDirectionsTransportType::Walking,
        };
        // SAFETY: setters of the new request with live map items.
        unsafe {
            request.setSource(Some(&map_item(origin)));
            request.setDestination(Some(&map_item(destination)));
            request.setTransportType(kind);
        }
        // SAFETY: the designated initializer with a live request.
        let directions = unsafe { MKDirections::initWithRequest(MKDirections::alloc(), &request) };
        let handler = RcBlock::new(move |response: *mut MKDirectionsResponse, error: *mut NSError| {
            pooled(|| {
                // SAFETY: MapKit passes a valid response or null, for the length of the call.
                completion.finish(match unsafe { response.as_ref() } {
                    Some(response) => road_path(response, transport),
                    None => Err(failure(error, "directions")),
                });
            });
        });
        // SAFETY: MapKit copies the block and calls it on the main queue.
        unsafe { directions.calculateDirectionsWithCompletionHandler(RcBlock::as_ptr(&handler)) };
        // SAFETY: `cancel` on the object that started the request, from the main queue.
        Some(Box::new(move || unsafe { directions.cancel() }) as Cancel)
    })
    .await
}

fn coordinate(value: LocationCoordinates) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D { latitude: value.latitude, longitude: value.longitude }
}

fn map_item(value: LocationCoordinates) -> Retained<MKMapItem> {
    // SAFETY: the initializer over a coordinate value.
    let placemark = unsafe { MKPlacemark::initWithCoordinate(MKPlacemark::alloc(), coordinate(value)) };
    // SAFETY: the initializer with a live placemark.
    unsafe { MKMapItem::initWithPlacemark(MKMapItem::alloc(), &placemark) }
}

fn road_path(
    response: &MKDirectionsResponse,
    transport: LocationRoadTransport,
) -> Result<LocationRoadPath, LocationGeoError> {
    // SAFETY: a property read of a live response.
    let route = unsafe { response.routes() }.firstObject().ok_or(LocationGeoError::NoRoute)?;
    // SAFETY: property reads of a live route and its line.
    let (polyline, distance) = unsafe { (route.polyline(), route.distance()) };
    // SAFETY: as above.
    let count = unsafe { polyline.pointCount() };
    let mut raw = vec![CLLocationCoordinate2D { latitude: 0.0, longitude: 0.0 }; count];
    if let Some(first) = NonNull::new(raw.as_mut_ptr()) {
        // SAFETY: the buffer holds exactly the `count` points of the range.
        unsafe { polyline.getCoordinates_range(first, NSRange::new(0, count)) };
    }
    let points: Vec<LocationCoordinates> =
        raw.iter().filter_map(|point| LocationCoordinates::new(point.latitude, point.longitude).ok()).collect();
    if points.len() < 2 {
        return Err(LocationGeoError::NoRoute);
    }
    Ok(LocationRoadPath { points, distance_meters: distance, transport })
}

fn place(item: &MKMapItem) -> Option<LocationPlace> {
    // SAFETY: property reads of a live map item and its placemark.
    let (placemark, item_name, identifier) = unsafe { (item.placemark(), item.name(), item.identifier()) };
    // SAFETY: as above.
    let point = unsafe { placemark.coordinate() };
    let Ok(coordinates) = LocationCoordinates::new(point.latitude, point.longitude) else {
        LOG.debug("Dropped a map item with invalid coordinates", &[]);
        return None;
    };
    // SAFETY: as above.
    let (placemark_name, thoroughfare) = unsafe { (placemark.name(), placemark.thoroughfare()) };
    let name = first_non_empty([item_name, placemark_name, thoroughfare])
        .unwrap_or_else(|| coordinate_name(coordinates));
    // SAFETY: as above.
    let place_id = identifier.map(|identifier| unsafe { identifier.identifierString() }.to_string());
    match LocationPlace::new(&name, address(&placemark).as_deref(), coordinates, place_id.as_deref()) {
        Ok(place) => Some(place),
        Err(error) => {
            LOG.debug("Dropped a map item the place contract rejected", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

fn described(placemark: &CLPlacemark, coordinates: LocationCoordinates) -> Option<LocationPlace> {
    // SAFETY: property reads of a live placemark.
    let names = unsafe { [placemark.name(), placemark.thoroughfare(), placemark.locality()] };
    let name = first_non_empty(names).unwrap_or_else(|| coordinate_name(coordinates));
    match LocationPlace::new(&name, address(placemark).as_deref(), coordinates, None) {
        Ok(place) => Some(place),
        Err(error) => {
            LOG.debug("Dropped a placemark the place contract rejected", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

fn address(placemark: &CLPlacemark) -> Option<String> {
    let text = |value: Option<Retained<NSString>>| value.map(|value| value.to_string());
    // SAFETY: property reads of a live placemark.
    let (thoroughfare, number, sub_locality, locality, area) = unsafe {
        (
            placemark.thoroughfare(),
            placemark.subThoroughfare(),
            placemark.subLocality(),
            placemark.locality(),
            placemark.administrativeArea(),
        )
    };
    let street = [text(thoroughfare), text(number)].into_iter().flatten().collect::<Vec<_>>().join(", ");
    let parts = [
        street,
        text(sub_locality).unwrap_or_default(),
        text(locality).unwrap_or_default(),
        text(area).unwrap_or_default(),
    ];
    let present: Vec<&str> = parts.iter().map(String::as_str).filter(|part| !part.is_empty()).collect();
    address_line(&present)
}

fn first_non_empty(values: [Option<Retained<NSString>>; 3]) -> Option<String> {
    values
        .into_iter()
        .flatten()
        .map(|value| value.to_string().trim().to_owned())
        .find(|value| !value.is_empty())
}

/// The geo error for what a completion handler reported instead of an answer.
fn failure(error: *mut NSError, operation: &'static str) -> LocationGeoError {
    // SAFETY: the framework passes a valid error or null, for the length of the call.
    let Some(error) = (unsafe { error.as_ref() }) else {
        return mapped(ErrorFramework::Other, 0, "MapKit answered nothing.".to_owned(), operation);
    };
    let domain = error.domain().to_string();
    // SAFETY: constant strings the frameworks export.
    let (map_kit, core_location) = unsafe { (MKErrorDomain.to_string(), kCLErrorDomain.to_string()) };
    let framework = if domain == map_kit {
        ErrorFramework::MapKit
    } else if domain == core_location {
        ErrorFramework::CoreLocation
    } else {
        ErrorFramework::Other
    };
    mapped(framework, error.code(), error.localizedDescription().to_string(), operation)
}
