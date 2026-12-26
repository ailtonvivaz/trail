//! Turns React Native's CDP `Network.*` events into the same observations the intercepting proxy
//! emits, so everything downstream (artifact store, flows, bodies, HAR, live stream) is the same.
//!
//! Order mirrors the proxy: the request when it is sent, then on completion the response with its
//! body followed by a timing event. `requestId`s restart on every JS reload, so flow ids carry the
//! session's connection generation.
//!
//! React Native 0.86 hands every debugger session a copy of each Network event once several
//! sessions enabled the domain (three sessions, three `requestWillBeSent` per fetch), so repeats
//! of a request id are dropped. Times are the host's clock, like the proxy's; the device clock
//! (`wallTime`) can be off on an emulator and would invert the flow's order.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fmt;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::Deserialize;
use serde_json::Value;
use trail_base::{SharedClock, TrailError};

use crate::network::network_body_capture::{NetworkBodyCapture, NetworkProxyObservation, NetworkTrafficdBody};
use crate::support::{text, wall_clock};
use crate::tools::network_event_models::{
    NetworkEvent, NetworkFailureKind, NetworkFailureStage, NetworkHeaders, NetworkTiming,
};

const CLOSED_LIMIT: usize = 2_048;

/// An event that could not be mapped.
#[derive(Debug)]
pub enum ReactNativeNetworkMappingError {
    Payload(serde_json::Error),
    Event(TrailError),
}

impl fmt::Display for ReactNativeNetworkMappingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Payload(error) => error.fmt(f),
            Self::Event(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for ReactNativeNetworkMappingError {}

impl From<serde_json::Error> for ReactNativeNetworkMappingError {
    fn from(error: serde_json::Error) -> Self {
        Self::Payload(error)
    }
}

impl From<TrailError> for ReactNativeNetworkMappingError {
    fn from(error: TrailError) -> Self {
        Self::Event(error)
    }
}

type MappingResult<T> = Result<T, ReactNativeNetworkMappingError>;

struct PendingRequest {
    started_at: f64,
    url: String,
}

struct PendingResponse {
    status: i64,
    status_text: Option<String>,
    headers: NetworkHeaders,
    mime_type: Option<String>,
}

pub struct ReactNativeNetworkMapper {
    generation: u64,
    clock: SharedClock,
    requests: HashMap<String, PendingRequest>,
    responses: HashMap<String, PendingResponse>,
    /// Closed request ids, bounded, so late repeats of a finished flow are dropped too.
    closed: HashSet<String>,
    closed_order: VecDeque<String>,
}

impl ReactNativeNetworkMapper {
    pub fn new(generation: u64, clock: SharedClock) -> Self {
        Self {
            generation,
            clock,
            requests: HashMap::new(),
            responses: HashMap::new(),
            closed: HashSet::new(),
            closed_order: VecDeque::new(),
        }
    }

    pub fn flow_id(&self, request_id: &str) -> String {
        format!("rn-{}-{request_id}", self.generation)
    }

    /// `None` for a repeat of a request already seen.
    pub fn request(&mut self, params: &str) -> MappingResult<Option<NetworkProxyObservation>> {
        let event: RequestWillBeSent = serde_json::from_str(params)?;
        if self.requests.contains_key(&event.request_id) || self.closed.contains(&event.request_id) {
            return Ok(None);
        }
        let url = event.request.url;
        self.requests.insert(
            event.request_id.clone(),
            PendingRequest { started_at: event.timestamp.unwrap_or(0.0), url: url.clone() },
        );
        let headers = headers(event.request.headers);
        let body = event.request.post_data.and_then(|data| capture(data.as_bytes(), &headers, None, Some(&url)));
        let observation = NetworkEvent::request(
            self.flow_id(&event.request_id),
            wall_clock(),
            Some(self.clock.now()),
            event.request.method,
            url,
            headers,
            body.as_ref().map(|body| body.summary(None)).transpose()?,
        )?;
        Ok(Some(NetworkProxyObservation::new(observation, body)))
    }

    pub fn response(&mut self, params: &str) -> MappingResult<()> {
        let event: ResponseReceived = serde_json::from_str(params)?;
        if self.responses.contains_key(&event.request_id) || self.closed.contains(&event.request_id) {
            return Ok(());
        }
        self.responses.insert(
            event.request_id,
            PendingResponse {
                status: event.response.status,
                status_text: event.response.status_text.filter(|text| !text.is_empty()),
                headers: headers(event.response.headers),
                mime_type: event.response.mime_type,
            },
        );
        Ok(())
    }

    /// The request id whose body should be fetched now, with when it finished; `None` when the
    /// response never arrived.
    pub fn finished(&self, params: &str) -> MappingResult<Option<(String, f64)>> {
        let event: LoadingFinished = serde_json::from_str(params)?;
        if !self.responses.contains_key(&event.request_id) || self.closed.contains(&event.request_id) {
            return Ok(None);
        }
        Ok(Some((event.request_id, event.timestamp.unwrap_or(0.0))))
    }

    /// The response (with its body when the target gave one) and timing, closing the flow.
    pub fn completion(
        &mut self,
        request_id: &str,
        finished_at: f64,
        body: Option<CdpResponseBody>,
    ) -> MappingResult<Vec<NetworkProxyObservation>> {
        let Some(response) = self.responses.remove(request_id) else { return Ok(Vec::new()) };
        let request = self.requests.remove(request_id);
        self.close(request_id);
        let content_type =
            response.headers.get("content-type").and_then(|values| values.first()).cloned().or(response.mime_type);
        let captured = body.and_then(|body| body.bytes()).and_then(|bytes| {
            capture(&bytes, &response.headers, content_type, request.as_ref().map(|request| request.url.as_str()))
        });
        let now = self.clock.now();
        let response_event = NetworkEvent::response(
            self.flow_id(request_id),
            wall_clock(),
            Some(now),
            response.status,
            response.status_text,
            response.headers,
            captured.as_ref().map(|body| body.summary(None)).transpose()?,
        )?;
        let mut observations = vec![NetworkProxyObservation::new(response_event, captured)];
        if let Some(request) = request
            && finished_at >= request.started_at
            && request.started_at > 0.0
        {
            let timing = NetworkEvent::timing(
                self.flow_id(request_id),
                wall_clock(),
                Some(now),
                NetworkTiming::new(Some((finished_at - request.started_at) * 1_000.0), Vec::new())?,
            )?;
            observations.push(NetworkProxyObservation::from(timing));
        }
        Ok(observations)
    }

    /// `None` for a repeat of a flow already closed.
    pub fn failed(&mut self, params: &str) -> MappingResult<Option<NetworkProxyObservation>> {
        let event: LoadingFailed = serde_json::from_str(params)?;
        if self.closed.contains(&event.request_id) {
            return Ok(None);
        }
        self.requests.remove(&event.request_id);
        self.responses.remove(&event.request_id);
        self.close(&event.request_id);
        let canceled = event.canceled == Some(true);
        let message = if event.error_text.is_empty() {
            "Request failed".to_owned()
        } else {
            text::prefix(&event.error_text, 1_024).to_owned()
        };
        let failure = NetworkEvent::failure(
            self.flow_id(&event.request_id),
            wall_clock(),
            Some(self.clock.now()),
            NetworkFailureStage::Response,
            Some(if canceled { NetworkFailureKind::Cancelled } else { NetworkFailureKind::Unknown }),
            Some(if canceled { "cancelled" } else { "loading_failed" }.to_owned()),
            message,
        )?;
        Ok(Some(NetworkProxyObservation::from(failure)))
    }

    fn close(&mut self, request_id: &str) {
        if !self.closed.insert(request_id.to_owned()) {
            return;
        }
        self.closed_order.push_back(request_id.to_owned());
        if self.closed_order.len() > CLOSED_LIMIT
            && let Some(oldest) = self.closed_order.pop_front()
        {
            self.closed.remove(&oldest);
        }
    }
}

fn headers(raw: Option<BTreeMap<String, Value>>) -> NetworkHeaders {
    let mut result = NetworkHeaders::new();
    for (name, value) in raw.unwrap_or_default() {
        // CDP joins repeated headers with "\n".
        result
            .entry(name.to_lowercase())
            .or_default()
            .extend(header_text(&value).split('\n').filter(|line| !line.is_empty()).map(str::to_owned));
    }
    result
}

/// Header values are strings in CDP, but some targets send numbers; both are accepted.
fn header_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Number(number) => match number.as_f64() {
            Some(value) if value.round() == value => format!("{}", value as i64),
            _ => number.to_string(),
        },
        _ => String::new(),
    }
}

fn capture(
    data: &[u8],
    headers: &NetworkHeaders,
    content_type: Option<String>,
    url: Option<&str>,
) -> Option<NetworkTrafficdBody> {
    let first = |name: &str| headers.get(name).and_then(|values| values.first()).map(String::as_str);
    let mut capture = NetworkBodyCapture::default();
    capture.observe(data);
    capture.captured_body(
        content_type.as_deref().or_else(|| first("content-type")),
        // CDP hands the body already decoded.
        None,
        first("content-disposition"),
        url,
    )
}

// MARK: - CDP payloads (only the fields Trail reads)

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RequestWillBeSent {
    request_id: String,
    timestamp: Option<f64>,
    request: CdpRequest,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CdpRequest {
    url: String,
    method: String,
    headers: Option<BTreeMap<String, Value>>,
    post_data: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResponseReceived {
    request_id: String,
    response: CdpResponse,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CdpResponse {
    status: i64,
    status_text: Option<String>,
    headers: Option<BTreeMap<String, Value>>,
    mime_type: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoadingFinished {
    request_id: String,
    timestamp: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoadingFailed {
    request_id: String,
    error_text: String,
    canceled: Option<bool>,
}

/// `Network.getResponseBody` result.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CdpResponseBody {
    pub body: String,
    pub base64_encoded: bool,
}

impl CdpResponseBody {
    pub fn bytes(&self) -> Option<Vec<u8>> {
        if self.base64_encoded { STANDARD.decode(&self.body).ok() } else { Some(self.body.clone().into_bytes()) }
    }
}
