//! A deterministic, side-effect-free HAR 1.2 encoder.

use std::collections::BTreeMap;
use std::fmt;

use base64::Engine;
use serde::{Deserialize, Serialize};

use crate::support::swift_json;
use crate::support::url_components::UrlComponents;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkHARHeader {
    pub name: String,
    pub value: String,
}

impl NetworkHARHeader {
    pub fn new(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self { name: name.into(), value: value.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkHARQueryItem {
    pub name: String,
    pub value: String,
}

impl NetworkHARQueryItem {
    pub fn new(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self { name: name.into(), value: value.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkHARCookie {
    pub name: String,
    pub value: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub domain: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub expires: Option<String>,
    #[serde(rename = "httpOnly", skip_serializing_if = "Option::is_none", default)]
    pub http_only: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub secure: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NetworkHARBody {
    pub data: Vec<u8>,
    pub media_type: String,
    pub charset: Option<String>,
    pub content_encoding: Option<String>,
    pub filename: Option<String>,
}

impl NetworkHARBody {
    pub fn new(data: Vec<u8>, media_type: impl Into<String>) -> Self {
        Self { data, media_type: media_type.into(), charset: None, content_encoding: None, filename: None }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkHARRequest {
    pub method: String,
    pub url: String,
    pub http_version: String,
    pub headers: Vec<NetworkHARHeader>,
    pub query_string: Vec<NetworkHARQueryItem>,
    pub cookies: Vec<NetworkHARCookie>,
    pub body: Option<NetworkHARBody>,
    pub headers_size: i64,
    pub body_size: i64,
}

impl NetworkHARRequest {
    /// A request without query items, cookies or body, of unknown header size.
    pub fn new(
        method: impl Into<String>,
        url: impl Into<String>,
        http_version: impl Into<String>,
        headers: Vec<NetworkHARHeader>,
    ) -> Self {
        Self {
            method: method.into(),
            url: url.into(),
            http_version: http_version.into(),
            headers,
            query_string: Vec::new(),
            cookies: Vec::new(),
            body: None,
            headers_size: -1,
            body_size: 0,
        }
    }

    /// Sets the body; the body size is its byte count unless `body_size` is given.
    pub fn with_body(mut self, body: Option<NetworkHARBody>, body_size: Option<i64>) -> Self {
        self.body_size = body_size.unwrap_or_else(|| body.as_ref().map_or(0, |body| body.data.len() as i64));
        self.body = body;
        self
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkHARResponse {
    pub status: i64,
    pub status_text: String,
    pub http_version: String,
    pub headers: Vec<NetworkHARHeader>,
    pub cookies: Vec<NetworkHARCookie>,
    pub body: NetworkHARBody,
    pub redirect_url: String,
    pub headers_size: i64,
    pub body_size: i64,
    pub compression: Option<i64>,
}

impl NetworkHARResponse {
    /// A response without cookies or redirect, of unknown header size; the body size is the
    /// body's byte count unless `body_size` is given.
    pub fn new(
        status: i64,
        status_text: impl Into<String>,
        http_version: impl Into<String>,
        headers: Vec<NetworkHARHeader>,
        body: NetworkHARBody,
        body_size: Option<i64>,
    ) -> Self {
        let body_size = body_size.unwrap_or(body.data.len() as i64);
        Self {
            status,
            status_text: status_text.into(),
            http_version: http_version.into(),
            headers,
            cookies: Vec::new(),
            body,
            redirect_url: String::new(),
            headers_size: -1,
            body_size,
            compression: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NetworkHARTimings {
    pub blocked: Option<f64>,
    pub dns: Option<f64>,
    pub connect: Option<f64>,
    pub send: f64,
    pub wait: f64,
    pub receive: f64,
    pub ssl: Option<f64>,
}

impl NetworkHARTimings {
    pub fn new(send: f64, wait: f64, receive: f64) -> Self {
        Self { blocked: None, dns: None, connect: None, send, wait, receive, ssl: None }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkHARFlow {
    pub flow_id: String,
    pub started_date_time: String,
    pub total_milliseconds: f64,
    pub request: NetworkHARRequest,
    pub response: NetworkHARResponse,
    pub timings: NetworkHARTimings,
    pub server_ip_address: Option<String>,
    pub connection: Option<String>,
    pub comment: Option<String>,
}

impl NetworkHARFlow {
    pub fn new(
        flow_id: impl Into<String>,
        started_date_time: impl Into<String>,
        total_milliseconds: f64,
        request: NetworkHARRequest,
        response: NetworkHARResponse,
        timings: NetworkHARTimings,
    ) -> Self {
        Self {
            flow_id: flow_id.into(),
            started_date_time: started_date_time.into(),
            total_milliseconds,
            request,
            response,
            timings,
            server_ip_address: None,
            connection: None,
            comment: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkHARExporterError {
    InvalidFlow { flow_id: String, field: String },
    EncodingFailed { description: String },
}

impl fmt::Display for NetworkHARExporterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidFlow { flow_id, field } => write!(f, "invalidFlow(flowID: {flow_id:?}, field: {field:?})"),
            Self::EncodingFailed { description } => write!(f, "encodingFailed(description: {description:?})"),
        }
    }
}

impl std::error::Error for NetworkHARExporterError {}

/// A deterministic, side-effect-free HAR 1.2 encoder.
pub struct NetworkHARExporter;

impl NetworkHARExporter {
    /// The archive of `flows`, created by "Trail" version "1".
    pub fn export(flows: &[NetworkHARFlow]) -> Result<Vec<u8>, NetworkHARExporterError> {
        Self::export_with_creator(flows, "Trail", "1")
    }

    pub fn export_with_creator(
        flows: &[NetworkHARFlow],
        creator_name: &str,
        creator_version: &str,
    ) -> Result<Vec<u8>, NetworkHARExporterError> {
        for flow in flows {
            Self::validate(flow)?;
        }
        let archive = Archive {
            log: Log {
                version: "1.2",
                creator: Creator { name: creator_name, version: creator_version },
                entries: flows.iter().map(Entry::new).collect(),
            },
        };
        swift_json::to_vec(&archive)
            .map_err(|error| NetworkHARExporterError::EncodingFailed { description: error.to_string() })
    }

    fn validate(flow: &NetworkHARFlow) -> Result<(), NetworkHARExporterError> {
        let invalid = |field: &str| NetworkHARExporterError::InvalidFlow {
            flow_id: flow.flow_id.clone(),
            field: field.to_owned(),
        };
        if flow.flow_id.is_empty() {
            return Err(invalid("flowID"));
        }
        if flow.started_date_time.is_empty() {
            return Err(invalid("startedDateTime"));
        }
        if !flow.total_milliseconds.is_finite() || flow.total_milliseconds < 0.0 {
            return Err(invalid("totalMilliseconds"));
        }
        if flow.request.method.is_empty() {
            return Err(invalid("request.method"));
        }
        if flow.request.url.is_empty() || UrlComponents::parse(&flow.request.url).is_none() {
            return Err(invalid("request.url"));
        }
        if flow.request.http_version.is_empty() {
            return Err(invalid("request.httpVersion"));
        }
        if !(0..=999).contains(&flow.response.status) {
            return Err(invalid("response.status"));
        }
        if flow.response.http_version.is_empty() {
            return Err(invalid("response.httpVersion"));
        }
        if flow.request.headers_size < -1
            || flow.request.body_size < -1
            || flow.response.headers_size < -1
            || flow.response.body_size < -1
        {
            return Err(invalid("sizes"));
        }
        let phases = [
            ("blocked", flow.timings.blocked),
            ("dns", flow.timings.dns),
            ("connect", flow.timings.connect),
            ("send", Some(flow.timings.send)),
            ("wait", Some(flow.timings.wait)),
            ("receive", Some(flow.timings.receive)),
            ("ssl", flow.timings.ssl),
        ];
        for (name, value) in phases {
            let Some(value) = value else { continue };
            if !value.is_finite() || value < 0.0 {
                return Err(invalid(&format!("timings.{name}")));
            }
        }
        Ok(())
    }
}

#[derive(Serialize)]
struct Archive<'a> {
    log: Log<'a>,
}

#[derive(Serialize)]
struct Log<'a> {
    version: &'static str,
    creator: Creator<'a>,
    entries: Vec<Entry<'a>>,
}

#[derive(Serialize)]
struct Creator<'a> {
    name: &'a str,
    version: &'a str,
}

#[derive(Serialize)]
struct Entry<'a> {
    #[serde(rename = "startedDateTime")]
    started_date_time: &'a str,
    time: f64,
    request: Request<'a>,
    response: Response<'a>,
    cache: BTreeMap<String, String>,
    timings: Timings,
    #[serde(rename = "serverIPAddress", skip_serializing_if = "Option::is_none")]
    server_ip_address: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    connection: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    comment: Option<&'a str>,
    #[serde(rename = "_trailFlowId")]
    trail_flow_id: &'a str,
}

impl<'a> Entry<'a> {
    fn new(flow: &'a NetworkHARFlow) -> Self {
        Self {
            started_date_time: &flow.started_date_time,
            time: flow.total_milliseconds,
            request: Request::new(&flow.request),
            response: Response::new(&flow.response),
            cache: BTreeMap::new(),
            timings: Timings::new(&flow.timings),
            server_ip_address: flow.server_ip_address.as_deref(),
            connection: flow.connection.as_deref(),
            comment: flow.comment.as_deref(),
            trail_flow_id: &flow.flow_id,
        }
    }
}

#[derive(Serialize)]
struct Request<'a> {
    method: &'a str,
    url: &'a str,
    #[serde(rename = "httpVersion")]
    http_version: &'a str,
    cookies: &'a [NetworkHARCookie],
    headers: &'a [NetworkHARHeader],
    #[serde(rename = "queryString")]
    query_string: &'a [NetworkHARQueryItem],
    #[serde(rename = "postData", skip_serializing_if = "Option::is_none")]
    post_data: Option<PostData<'a>>,
    #[serde(rename = "headersSize")]
    headers_size: i64,
    #[serde(rename = "bodySize")]
    body_size: i64,
}

impl<'a> Request<'a> {
    fn new(source: &'a NetworkHARRequest) -> Self {
        Self {
            method: &source.method,
            url: &source.url,
            http_version: &source.http_version,
            cookies: &source.cookies,
            headers: &source.headers,
            query_string: &source.query_string,
            post_data: source.body.as_ref().map(PostData::new),
            headers_size: source.headers_size,
            body_size: source.body_size,
        }
    }
}

#[derive(Serialize)]
struct PostData<'a> {
    #[serde(rename = "mimeType")]
    mime_type: &'a str,
    text: String,
    #[serde(rename = "_encoding")]
    encoding: &'static str,
    #[serde(rename = "_charset", skip_serializing_if = "Option::is_none")]
    charset: Option<&'a str>,
    #[serde(rename = "_contentEncoding", skip_serializing_if = "Option::is_none")]
    content_encoding: Option<&'a str>,
    #[serde(rename = "_filename", skip_serializing_if = "Option::is_none")]
    filename: Option<&'a str>,
}

impl<'a> PostData<'a> {
    fn new(body: &'a NetworkHARBody) -> Self {
        Self {
            mime_type: &body.media_type,
            text: base64::engine::general_purpose::STANDARD.encode(&body.data),
            encoding: "base64",
            charset: body.charset.as_deref(),
            content_encoding: body.content_encoding.as_deref(),
            filename: body.filename.as_deref(),
        }
    }
}

#[derive(Serialize)]
struct Response<'a> {
    status: i64,
    #[serde(rename = "statusText")]
    status_text: &'a str,
    #[serde(rename = "httpVersion")]
    http_version: &'a str,
    cookies: &'a [NetworkHARCookie],
    headers: &'a [NetworkHARHeader],
    content: Content<'a>,
    #[serde(rename = "redirectURL")]
    redirect_url: &'a str,
    #[serde(rename = "headersSize")]
    headers_size: i64,
    #[serde(rename = "bodySize")]
    body_size: i64,
}

impl<'a> Response<'a> {
    fn new(source: &'a NetworkHARResponse) -> Self {
        Self {
            status: source.status,
            status_text: &source.status_text,
            http_version: &source.http_version,
            cookies: &source.cookies,
            headers: &source.headers,
            content: Content::new(&source.body, source.compression),
            redirect_url: &source.redirect_url,
            headers_size: source.headers_size,
            body_size: source.body_size,
        }
    }
}

#[derive(Serialize)]
struct Content<'a> {
    size: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    compression: Option<i64>,
    #[serde(rename = "mimeType")]
    mime_type: &'a str,
    text: String,
    encoding: &'static str,
    #[serde(rename = "_charset", skip_serializing_if = "Option::is_none")]
    charset: Option<&'a str>,
    #[serde(rename = "_contentEncoding", skip_serializing_if = "Option::is_none")]
    content_encoding: Option<&'a str>,
    #[serde(rename = "_filename", skip_serializing_if = "Option::is_none")]
    filename: Option<&'a str>,
}

impl<'a> Content<'a> {
    fn new(body: &'a NetworkHARBody, compression: Option<i64>) -> Self {
        Self {
            size: body.data.len() as i64,
            compression,
            mime_type: &body.media_type,
            text: base64::engine::general_purpose::STANDARD.encode(&body.data),
            encoding: "base64",
            charset: body.charset.as_deref(),
            content_encoding: body.content_encoding.as_deref(),
            filename: body.filename.as_deref(),
        }
    }
}

#[derive(Serialize)]
struct Timings {
    blocked: f64,
    dns: f64,
    connect: f64,
    send: f64,
    wait: f64,
    receive: f64,
    ssl: f64,
}

impl Timings {
    fn new(source: &NetworkHARTimings) -> Self {
        Self {
            blocked: source.blocked.unwrap_or(-1.0),
            dns: source.dns.unwrap_or(-1.0),
            connect: source.connect.unwrap_or(-1.0),
            send: source.send,
            wait: source.wait,
            receive: source.receive,
            ssl: source.ssl.unwrap_or(-1.0),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn make_har_flow(timings: NetworkHARTimings) -> NetworkHARFlow {
        NetworkHARFlow::new(
            "flow-validation",
            "2026-08-04T12:00:00Z",
            6.0,
            NetworkHARRequest::new("GET", "https://example.test/", "HTTP/1.1", Vec::new()),
            NetworkHARResponse::new(
                200,
                "OK",
                "HTTP/1.1",
                Vec::new(),
                NetworkHARBody::new(Vec::new(), "application/octet-stream"),
                None,
            ),
            timings,
        )
    }

    fn entry(data: &[u8]) -> Value {
        let root: Value = serde_json::from_slice(data).unwrap();
        root["log"]["entries"][0].clone()
    }

    fn decode(text: &Value) -> Vec<u8> {
        base64::engine::general_purpose::STANDARD.decode(text.as_str().unwrap()).unwrap()
    }

    #[test]
    fn preserves_ordered_repeated_headers_complete_bodies_and_every_timing_phase() {
        let request_body = vec![0x00, 0x01, 0xfe, 0xff];
        let response_body = br#"{"ok":true}"#.to_vec();
        let mut request = NetworkHARRequest::new(
            "POST",
            "https://example.test/v1/items?a=1&a=2",
            "HTTP/2",
            vec![
                NetworkHARHeader::new("X-Trace", "one"),
                NetworkHARHeader::new("X-Trace", "two"),
                NetworkHARHeader::new("Content-Type", "application/octet-stream"),
            ],
        );
        request.query_string = vec![NetworkHARQueryItem::new("a", "1"), NetworkHARQueryItem::new("a", "2")];
        let mut posted = NetworkHARBody::new(request_body.clone(), "application/octet-stream");
        posted.content_encoding = Some("identity".into());
        posted.filename = Some("request.bin".into());
        request = request.with_body(Some(posted), Some(request_body.len() as i64));
        request.headers_size = 91;
        let mut returned = NetworkHARBody::new(response_body.clone(), "application/json");
        returned.charset = Some("utf-8".into());
        returned.content_encoding = Some("br".into());
        let mut response = NetworkHARResponse::new(
            201,
            "Created",
            "HTTP/2",
            vec![NetworkHARHeader::new("Set-Cookie", "a=1"), NetworkHARHeader::new("Set-Cookie", "b=2")],
            returned,
            Some(24),
        );
        response.headers_size = 82;
        response.compression = Some(12);
        let mut flow = NetworkHARFlow::new(
            "flow-01",
            "2026-08-04T12:34:56.789Z",
            30.5,
            request,
            response,
            NetworkHARTimings {
                blocked: Some(1.25),
                dns: Some(2.5),
                connect: Some(3.75),
                send: 4.0,
                wait: 11.0,
                receive: 8.0,
                ssl: Some(2.75),
            },
        );
        flow.server_ip_address = Some("203.0.113.42".into());
        flow.connection = Some("7".into());
        flow.comment = Some("complete".into());

        let data = NetworkHARExporter::export_with_creator(&[flow], "Trail Tests", "2026.8").unwrap();
        let root: Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(root["log"]["version"], "1.2");
        assert_eq!(root["log"]["creator"]["name"], "Trail Tests");
        assert_eq!(root["log"]["creator"]["version"], "2026.8");
        let entry = &root["log"]["entries"][0];
        assert_eq!(entry["_trailFlowId"], "flow-01");
        assert_eq!(entry["startedDateTime"], "2026-08-04T12:34:56.789Z");
        assert_eq!(entry["time"], 30.5);

        let request = &entry["request"];
        let names: Vec<&str> =
            request["headers"].as_array().unwrap().iter().map(|h| h["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["X-Trace", "X-Trace", "Content-Type"]);
        let values: Vec<&str> =
            request["headers"].as_array().unwrap().iter().map(|h| h["value"].as_str().unwrap()).collect();
        assert_eq!(values, ["one", "two", "application/octet-stream"]);
        let query: Vec<&str> =
            request["queryString"].as_array().unwrap().iter().map(|q| q["value"].as_str().unwrap()).collect();
        assert_eq!(query, ["1", "2"]);
        let post_data = &request["postData"];
        assert_eq!(post_data["_encoding"], "base64");
        assert_eq!(decode(&post_data["text"]), request_body);
        assert_eq!(post_data["_contentEncoding"], "identity");
        assert_eq!(post_data["_filename"], "request.bin");

        let response = &entry["response"];
        assert_eq!(response["bodySize"], 24);
        let values: Vec<&str> =
            response["headers"].as_array().unwrap().iter().map(|h| h["value"].as_str().unwrap()).collect();
        assert_eq!(values, ["a=1", "b=2"]);
        let content = &response["content"];
        assert_eq!(content["encoding"], "base64");
        assert_eq!(content["size"], response_body.len());
        assert_eq!(content["compression"], 12);
        assert_eq!(content["_charset"], "utf-8");
        assert_eq!(content["_contentEncoding"], "br");
        assert_eq!(decode(&content["text"]), response_body);

        let timings = &entry["timings"];
        assert_eq!(timings["blocked"], 1.25);
        assert_eq!(timings["dns"], 2.5);
        assert_eq!(timings["connect"], 3.75);
        assert_eq!(timings["send"], 4);
        assert_eq!(timings["wait"], 11);
        assert_eq!(timings["receive"], 8);
        assert_eq!(timings["ssl"], 2.75);
    }

    #[test]
    fn unknown_optional_timing_phases_use_har_minus_one_without_changing_measured_phases() {
        let data = NetworkHARExporter::export(&[make_har_flow(NetworkHARTimings::new(1.0, 2.0, 3.0))]).unwrap();
        let timings = entry(&data)["timings"].clone();
        assert_eq!(timings["blocked"], -1);
        assert_eq!(timings["dns"], -1);
        assert_eq!(timings["connect"], -1);
        assert_eq!(timings["send"], 1);
        assert_eq!(timings["wait"], 2);
        assert_eq!(timings["receive"], 3);
        assert_eq!(timings["ssl"], -1);
    }

    #[test]
    fn encoding_is_deterministic() {
        let flow = make_har_flow(NetworkHARTimings::new(1.0, 2.0, 3.0));
        let first = NetworkHARExporter::export(std::slice::from_ref(&flow)).unwrap();
        assert_eq!(first, NetworkHARExporter::export(&[flow]).unwrap());
        assert_eq!(
            String::from_utf8(first).unwrap(),
            concat!(
                r#"{"log":{"creator":{"name":"Trail","version":"1"},"entries":[{"_trailFlowId":"flow-validation","#,
                r#""cache":{},"request":{"bodySize":0,"cookies":[],"headers":[],"headersSize":-1,"httpVersion":"HTTP\/1.1","#,
                r#""method":"GET","queryString":[],"url":"https:\/\/example.test\/"},"response":{"bodySize":0,"#,
                r#""content":{"encoding":"base64","mimeType":"application\/octet-stream","size":0,"text":""},"cookies":[],"#,
                r#""headers":[],"headersSize":-1,"httpVersion":"HTTP\/1.1","redirectURL":"","status":200,"statusText":"OK"},"#,
                r#""startedDateTime":"2026-08-04T12:00:00Z","time":6,"timings":{"blocked":-1,"connect":-1,"dns":-1,"#,
                r#""receive":3,"send":1,"ssl":-1,"wait":2}}],"version":"1.2"}}"#
            )
        );
    }

    #[test]
    fn invalid_timing_is_rejected_with_the_flow_identity() {
        let flow = make_har_flow(NetworkHARTimings::new(1.0, f64::NEG_INFINITY, 3.0));
        assert_eq!(
            NetworkHARExporter::export(&[flow]).unwrap_err(),
            NetworkHARExporterError::InvalidFlow { flow_id: "flow-validation".into(), field: "timings.wait".into() }
        );
    }
}
