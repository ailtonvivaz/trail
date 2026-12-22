//! React Native's CDP network events becoming the same observations the proxy emits. The payloads
//! have the shape a React Native app in Debug sends.

use trail_base::testing::FakeRuntimeClock;
use trail_network::{
    CdpResponseBody, NetworkEventKind, NetworkFailureKind, NetworkProxyObservation, ReactNativeNetworkMapper,
};

const REQUEST_WILL_BE_SENT: &str = r#"
{"requestId":"65986342","loaderId":"","documentURL":"mobile","timestamp":1793453674.445297,
 "wallTime":1793453674.445297,"type":"Other","initiator":{"type":"script"},
 "request":{"url":"https://api.example.com/json","method":"GET",
   "headers":{"User-Agent":"okhttp/4.12.0","Accept-Encoding":"zstd, br, gzip"}}}
"#;

const RESPONSE_RECEIVED: &str = r#"
{"requestId":"65986342","timestamp":1793453675.403212,"type":"Other","hasExtraInfo":false,
 "response":{"url":"https://api.example.com/json","status":200,"statusText":"",
   "headers":{"Content-Type":"application/json","Content-Length":429,"Set-Cookie":"a=1\nb=2"},
   "mimeType":"application/json","encodedDataLength":429}}
"#;

const LOADING_FINISHED: &str = r#"{"requestId":"65986342","timestamp":1793453675.133297,"encodedDataLength":429}"#;

const LOADING_FAILED: &str =
    r#"{"requestId":"7","timestamp":1.0,"type":"Other","errorText":"Network request failed","canceled":false}"#;

const BODY: &str = r#"{"slideshow":{"author":"Ada Lovelace"}}"#;

fn mapper(generation: u64) -> ReactNativeNetworkMapper {
    ReactNativeNetworkMapper::new(generation, std::sync::Arc::new(FakeRuntimeClock::new(0)))
}

fn text_body() -> CdpResponseBody {
    CdpResponseBody { body: BODY.to_owned(), base64_encoded: false }
}

fn answered(mapper: &mut ReactNativeNetworkMapper) {
    mapper.request(REQUEST_WILL_BE_SENT).unwrap();
    mapper.response(RESPONSE_RECEIVED).unwrap();
}

fn kinds(observations: &[NetworkProxyObservation]) -> Vec<NetworkEventKind> {
    observations.iter().map(|observation| observation.event.kind).collect()
}

fn header<'a>(observation: &'a NetworkProxyObservation, name: &str) -> Vec<&'a str> {
    let headers = observation.event.headers.as_ref().expect("headers");
    headers.get(name).expect(name).iter().map(String::as_str).collect()
}

#[test]
fn a_fetch_becomes_request_response_with_body_and_timing_like_the_proxy_emits() {
    let mut mapper = mapper(1);
    let request = mapper.request(REQUEST_WILL_BE_SENT).unwrap().expect("a request");
    assert_eq!(request.event.kind, NetworkEventKind::Request);
    assert_eq!(request.event.flow_id, "rn-1-65986342");
    assert_eq!(request.event.method.as_deref(), Some("GET"));
    assert_eq!(request.event.url.as_deref(), Some("https://api.example.com/json"));
    assert_eq!(header(&request, "user-agent"), ["okhttp/4.12.0"]);

    mapper.response(RESPONSE_RECEIVED).unwrap();
    let (request_id, finished_at) = mapper.finished(LOADING_FINISHED).unwrap().expect("a finished load");
    assert_eq!(request_id, "65986342");

    let completion = mapper.completion(&request_id, finished_at, Some(text_body())).unwrap();
    assert_eq!(kinds(&completion), [NetworkEventKind::Response, NetworkEventKind::Timing]);
    let response = &completion[0];
    assert_eq!(response.event.status, Some(200));
    assert_eq!(response.event.status_text, None);
    assert_eq!(header(response, "content-length"), ["429"]);
    assert_eq!(header(response, "set-cookie"), ["a=1", "b=2"]);
    let captured = response.captured_body.as_ref().expect("a captured body");
    assert_eq!(captured.data, BODY.as_bytes());
    assert_eq!(captured.media_type.as_deref(), Some("application/json"));
    assert_eq!(response.event.body.as_ref().map(|body| body.byte_count), Some(BODY.len() as i64));
    let total = completion[1].event.timing.as_ref().and_then(|timing| timing.total_milliseconds).expect("a total");
    assert!((total - 688.0).abs() < 1.0, "{total}");
}

#[test]
fn a_base64_body_is_decoded_before_capture() {
    let mut mapper = mapper(2);
    answered(&mut mapper);
    // The four first bytes of a PNG, as base64.
    let body = CdpResponseBody { body: "iVBORw==".to_owned(), base64_encoded: true };

    let completion = mapper.completion("65986342", 0.0, Some(body)).unwrap();

    let captured = completion[0].captured_body.as_ref().expect("a captured body");
    assert_eq!(captured.data, [0x89, 0x50, 0x4E, 0x47]);
    // No usable timestamps: no timing event rather than a negative duration.
    assert_eq!(completion.len(), 1);
}

#[test]
fn a_body_the_target_cannot_give_still_closes_the_flow() {
    let mut mapper = mapper(1);
    answered(&mut mapper);

    let completion = mapper.completion("65986342", 1_793_453_675.133_297, None).unwrap();

    assert_eq!(completion[0].event.kind, NetworkEventKind::Response);
    assert!(completion[0].captured_body.is_none());
}

#[test]
fn a_failed_load_is_an_error_event_and_finishing_without_a_response_fetches_nothing() {
    let mut mapper = mapper(1);
    let failed = mapper.failed(LOADING_FAILED).unwrap().expect("a failure");
    assert_eq!(failed.event.kind, NetworkEventKind::Error);
    assert_eq!(failed.event.error_message.as_deref(), Some("Network request failed"));
    assert_eq!(failed.event.failure_kind, Some(NetworkFailureKind::Unknown));
    assert_eq!(mapper.finished(r#"{"requestId":"9","timestamp":1}"#).unwrap(), None);
}

#[test]
fn copies_of_the_same_event_make_one_flow() {
    let mut mapper = mapper(1);
    assert!(mapper.request(REQUEST_WILL_BE_SENT).unwrap().is_some());
    assert!(mapper.request(REQUEST_WILL_BE_SENT).unwrap().is_none());
    mapper.response(RESPONSE_RECEIVED).unwrap();
    mapper.response(RESPONSE_RECEIVED).unwrap();
    let (request_id, finished_at) = mapper.finished(LOADING_FINISHED).unwrap().expect("a finished load");
    assert_eq!(mapper.completion(&request_id, finished_at, None).unwrap().len(), 2);
    // Late copies after the flow closed change nothing.
    assert_eq!(mapper.finished(LOADING_FINISHED).unwrap(), None);
    assert!(mapper.request(REQUEST_WILL_BE_SENT).unwrap().is_none());
    mapper.response(RESPONSE_RECEIVED).unwrap();
    assert_eq!(mapper.finished(LOADING_FINISHED).unwrap(), None);
}

#[test]
fn request_ids_restart_after_a_reload_so_flow_ids_carry_the_generation() {
    assert_ne!(mapper(1).flow_id("2"), mapper(2).flow_id("2"));
}
