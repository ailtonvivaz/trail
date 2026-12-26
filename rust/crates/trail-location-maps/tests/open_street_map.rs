use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_location::{
    LocationCoordinates, LocationGeoError, LocationGeoService, LocationPlace, LocationRoadPath, LocationRoadTransport,
};
use trail_location_maps::{
    MapHttpClient, MapHttpError, MapHttpResponse, OpenStreetMapLocationGeoService, RequestGate,
};

type Headers = Vec<(String, String)>;

/// Answers in order and records each URL and its headers.
#[derive(Default)]
struct CannedClient {
    answers: Mutex<VecDeque<Result<MapHttpResponse, MapHttpError>>>,
    requests: Mutex<Vec<(String, Headers)>>,
}

#[async_trait]
impl MapHttpClient for CannedClient {
    async fn get(&self, url: &str, headers: &[(&str, &str)]) -> Result<MapHttpResponse, MapHttpError> {
        let headers = headers.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect();
        self.requests.lock().unwrap().push((url.to_owned(), headers));
        self.answers.lock().unwrap().pop_front().expect("an answer for the request")
    }
}

impl CannedClient {
    fn urls(&self) -> Vec<String> {
        self.requests.lock().unwrap().iter().map(|(url, _)| url.clone()).collect()
    }
}

fn answer(status: u16, body: &str) -> Result<MapHttpResponse, MapHttpError> {
    Ok(MapHttpResponse { status, body: body.as_bytes().to_vec() })
}

fn service(
    answers: impl IntoIterator<Item = Result<MapHttpResponse, MapHttpError>>,
) -> (OpenStreetMapLocationGeoService, Arc<CannedClient>) {
    let client = Arc::new(CannedClient {
        answers: Mutex::new(answers.into_iter().collect()),
        ..CannedClient::default()
    });
    let service = OpenStreetMapLocationGeoService::new("Trail/1.2.3", client.clone())
        .with_endpoints("https://search.example.com", "https://routing.example.com")
        .with_request_gate(Arc::new(RequestGate::new(Duration::from_secs(1))));
    (service, client)
}

fn point(latitude: f64, longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(latitude, longitude).unwrap()
}

const SQUARE: &str = r#"{"osm_type":"way","osm_id":42,"lat":"10.5","lon":"20.25","name":"Example Square",
"display_name":"Example Square, Ada Street, Grace Town"}"#;

fn square() -> LocationPlace {
    LocationPlace::new("Example Square", Some("Ada Street, Grace Town"), point(10.5, 20.25), Some("osm:W42")).unwrap()
}

#[tokio::test]
async fn search_sends_the_query_around_the_point_and_reads_places() {
    let (service, client) = service([answer(200, &format!("[{SQUARE},{{\"lat\":\"x\",\"lon\":\"1\"}}]"))]);

    let places = service.search_places("  square ", Some(point(10.0, 20.0)), 100).await;

    assert_eq!(places, Ok(vec![square()]));
    assert_eq!(
        client.urls(),
        ["https://search.example.com/search?q=square&format=jsonv2&limit=40&viewbox=19.55%2C10.45%2C20.45%2C9.55"]
    );
    assert_eq!(
        client.requests.lock().unwrap()[0].1,
        [
            ("User-Agent".to_owned(), "Trail/1.2.3".to_owned()),
            ("Accept".to_owned(), "application/json".to_owned())
        ]
    );
}

#[tokio::test]
async fn a_blank_query_or_no_room_asks_nothing() {
    let (service, client) = service([]);

    assert_eq!(service.search_places(" ", None, 5).await, Ok(Vec::new()));
    assert_eq!(service.search_places("square", None, 0).await, Ok(Vec::new()));
    assert_eq!(client.urls(), Vec::<String>::new());
}

#[tokio::test]
async fn describe_keeps_the_point_asked_about() {
    let (service, _) = service([answer(200, SQUARE), answer(200, r#"{"error":"Unable to geocode"}"#)]);
    let asked = point(1.0, 2.0);

    let described = service.describe(asked).await;

    let expected = LocationPlace::new("Example Square", Some("Ada Street, Grace Town"), asked, None).unwrap();
    assert_eq!(described, Ok(Some(expected)));
    assert_eq!(service.describe(asked).await, Ok(None));
}

#[tokio::test]
async fn resolve_looks_up_the_key_of_the_id() {
    let (service, client) = service([answer(200, &format!("[{SQUARE}]")), answer(200, "[]")]);

    assert_eq!(service.resolve("osm:W42").await, Ok(square()));
    assert_eq!(service.resolve("osm:N7").await, Err(LocationGeoError::PlaceNotFound));
    assert_eq!(service.resolve("osm:N").await, Err(LocationGeoError::PlaceNotFound));
    assert_eq!(service.resolve("apple:W42").await, Err(LocationGeoError::PlaceNotFound));
    assert_eq!(client.urls()[0], "https://search.example.com/lookup?osm_ids=W42&format=jsonv2");
    assert_eq!(client.urls().len(), 2);
}

#[tokio::test]
async fn a_road_is_read_from_the_profile_of_its_transport() {
    let body = r#"{"code":"Ok","routes":[{"distance":12.5,"geometry":{"coordinates":[[20.0,10.0],[20.25,10.5]]}}]}"#;
    let (service, client) = service([answer(200, body)]);

    let road = service.road_path(point(10.0, 20.0), &square(), LocationRoadTransport::Walking).await;

    assert_eq!(
        road,
        Ok(LocationRoadPath {
            points: vec![point(10.0, 20.0), point(10.5, 20.25)],
            distance_meters: 12.5,
            transport: LocationRoadTransport::Walking,
        })
    );
    assert_eq!(
        client.urls(),
        ["https://routing.example.com/routed-foot/route/v1/driving/20.0,10.0;20.25,10.5?overview=full&geometries=geojson"]
    );
}

#[tokio::test]
async fn failures_of_the_services_are_told_apart() {
    let (service, _) = service([
        answer(400, r#"{"code":"NoSegment"}"#),
        answer(400, r#"{"code":"InvalidQuery"}"#),
        answer(429, ""),
        answer(503, ""),
        answer(200, "not json"),
        Err(MapHttpError("offline".to_owned())),
    ]);
    let destination = square();
    let road = || service.road_path(point(1.0, 2.0), &destination, LocationRoadTransport::Driving);
    let unavailable = |reason: &str| LocationGeoError::Unavailable { reason: reason.to_owned() };

    assert_eq!(road().await, Err(LocationGeoError::NoRoute));
    assert_eq!(road().await, Err(unavailable("routing answered InvalidQuery")));
    assert_eq!(road().await, Err(LocationGeoError::Throttled));
    assert_eq!(road().await, Err(unavailable("the map service answered HTTP 503")));
    assert_eq!(road().await, Err(unavailable("the map service answered something Trail cannot read")));
    assert_eq!(road().await, Err(unavailable("the map service could not be reached")));
}

#[tokio::test(start_paused = true)]
async fn searches_are_a_second_apart() {
    let (service, _) = service([answer(200, "[]"), answer(200, "[]")]);
    let started = tokio::time::Instant::now();

    service.search_places("square", None, 1).await.unwrap();
    service.search_places("square", None, 1).await.unwrap();

    assert_eq!(started.elapsed().as_secs(), 1);
}
