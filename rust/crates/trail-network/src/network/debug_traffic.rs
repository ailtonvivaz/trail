//! Read-only HTTP observations. The original archive entry never enters the journal.

use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::support::url_components::UrlComponents;
use crate::{
    NetworkBodyCapture, NetworkEvent, NetworkFailureStage, NetworkHeaders, NetworkProxyObservation, NetworkTiming,
    NetworkTrafficdBody,
};

#[async_trait]
pub trait DebugTraffic: Send + Sync {
    /// One complete exchange of the inspected app. A lost transport or an ended process ends the stream.
    async fn next(&self) -> TrailResult<Vec<NetworkProxyObservation>>;
    /// Idempotent. Success means the device confirmed that recording has stopped.
    async fn stop(&self) -> TrailResult<()>;
    /// Answers once recording is off after a `stop` that failed: the device came back and it was turned off there.
    async fn turned_off(&self);
}

#[derive(Deserialize)]
struct Entry {
    #[serde(rename = "startedDateTime")]
    started: String,
    time: Option<f64>,
    request: Request,
    response: Option<Response>,
}

#[derive(Deserialize)]
struct Request {
    method: String,
    url: String,
    #[serde(default)]
    headers: Vec<Header>,
    #[serde(rename = "postData")]
    body: Option<Content>,
}

#[derive(Deserialize)]
struct Response {
    status: i64,
    #[serde(default)]
    headers: Vec<Header>,
    content: Option<Content>,
}

#[derive(Deserialize)]
struct Content {
    text: Option<String>,
    encoding: Option<String>,
    #[serde(rename = "mimeType")]
    mime_type: Option<String>,
}

#[derive(Deserialize)]
struct Header {
    name: String,
    value: String,
}

fn invalid() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The HTTP archive entry is invalid.")
}

fn headers(fields: Vec<Header>) -> NetworkHeaders {
    let mut result = NetworkHeaders::new();
    for field in fields {
        let name = field.name.to_ascii_lowercase();
        if matches!(
            name.as_str(),
            "content-type" | "content-length" | "content-encoding" | "accept" | "accept-encoding"
        ) && !field.value.contains(char::is_control)
        {
            result.entry(name).or_default().push(field.value);
        }
    }
    result
}

fn body(content: Option<Content>) -> TrailResult<Option<NetworkTrafficdBody>> {
    let Some(Content { text: Some(text), encoding, mime_type }) = content else { return Ok(None) };
    let bytes = match encoding.as_deref() {
        None | Some("") => text.into_bytes(),
        Some("base64") => STANDARD.decode(text).map_err(|_| invalid())?,
        _ => return Err(invalid()),
    };
    let mut capture = NetworkBodyCapture::new(128 * 1024);
    capture.observe(&bytes);
    Ok(capture.captured_body(mime_type.as_deref(), None, None, None))
}

/// Largest entry read: two bodies of 1 MiB in base64, with their headers.
const MAX_ENTRY_BYTES: usize = 4 * 1024 * 1024;

/// Convert one attributed HAR entry atomically. No credentials, query, fragment, redirect targets,
/// arbitrary headers, status text or system error messages are copied from the archive.
pub fn http_archive_entry(data: &[u8], flow: &str) -> TrailResult<Vec<NetworkProxyObservation>> {
    if data.len() > MAX_ENTRY_BYTES {
        return Err(invalid());
    }
    let entry: Entry = serde_json::from_slice(data).map_err(|_| invalid())?;
    let at = entry.started;
    time::OffsetDateTime::parse(&at, &time::format_description::well_known::Rfc3339).map_err(|_| invalid())?;
    let request = entry.request;
    let url = UrlComponents::parse(&request.url).ok_or_else(invalid)?;
    let scheme = url.scheme.filter(|s| matches!(s.as_str(), "http" | "https")).ok_or_else(invalid)?;
    let host = url.host.filter(|h| !h.is_empty() && !h.contains(['@', '/', '?', '#', '\\'])).ok_or_else(invalid)?;
    let port = url.port.map(|port| format!(":{port}")).unwrap_or_default();
    let url = format!("{scheme}://{host}{port}{}", url.percent_encoded_path);
    let payload = body(request.body)?;
    let event = NetworkEvent::request(
        flow,
        &at,
        None,
        request.method,
        url,
        headers(request.headers),
        payload.as_ref().map(|b| b.summary(None)).transpose()?,
    )?;
    let mut observations = vec![NetworkProxyObservation::new(event, payload)];
    if let Some(response) = entry.response.filter(|r| r.status != 0) {
        let payload = body(response.content)?;
        let event = NetworkEvent::response(
            flow,
            &at,
            None,
            response.status,
            None,
            headers(response.headers),
            payload.as_ref().map(|b| b.summary(None)).transpose()?,
        )?;
        observations.push(NetworkProxyObservation::new(event, payload));
    } else {
        observations.push(
            NetworkEvent::failure(
                flow,
                &at,
                None,
                NetworkFailureStage::Unknown,
                None,
                None,
                "The request ended without an HTTP response.",
            )?
            .into(),
        );
    }
    if let Some(ms) = entry.time.filter(|ms| *ms >= 0.0) {
        observations.push(NetworkEvent::timing(flow, &at, None, NetworkTiming::new(Some(ms), vec![])?)?.into());
    }
    Ok(observations)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::NetworkEventKind;
    use serde_json::json;

    #[test]
    fn archive_omits_private_fields_and_counts_decoded_bytes() {
        let entry = json!({
            "startedDateTime":"2026-01-01T12:00:00Z","time":12.5,
            "request":{"method":"POST","url":"https://private@example.com:8443/path?private#private",
                "cookies":[{"value":"private"}],"queryString":[{"value":"private"}],
                "headers":[{"name":"Authorization","value":"private"},{"name":"Content-Type","value":"text/plain"}],
                "postData":{"text":"sample"}},
            "response":{"status":302,"redirectURL":"private","statusText":"private",
                "headers":[{"name":"Location","value":"private"},{"name":"Set-Cookie","value":"private"}],
                "content":{"encoding":"base64","text":"AAEC","size":999}}
        });
        let rows = http_archive_entry(&serde_json::to_vec(&entry).unwrap(), "flow").unwrap();
        assert_eq!(
            rows.iter().map(|r| r.event.kind).collect::<Vec<_>>(),
            [NetworkEventKind::Request, NetworkEventKind::Response, NetworkEventKind::Timing]
        );
        assert_eq!(rows[0].event.url.as_deref(), Some("https://example.com:8443/path"));
        assert_eq!(rows[0].captured_body.as_ref().unwrap().data, b"sample");
        assert_eq!(rows[1].captured_body.as_ref().unwrap().data, [0, 1, 2]);
        assert_eq!(rows[1].event.body.as_ref().unwrap().byte_count, 3);
        assert!(!format!("{rows:?}").contains("private"));
    }

    #[test]
    fn truncated_body_keeps_original_size_and_malformed_entries_reveal_nothing() {
        let mut entry = json!({"startedDateTime":"2026-01-01T12:00:00Z",
            "request":{"method":"GET","url":"https://example.com"},
            "response":{"status":200,"content":{"text":"a".repeat(131073)}}});
        let rows = http_archive_entry(&serde_json::to_vec(&entry).unwrap(), "flow").unwrap();
        let summary = rows[1].event.body.as_ref().unwrap();
        assert_eq!((summary.byte_count, summary.captured_byte_count, summary.truncated), (131073, 131072, true));
        entry["response"]["content"] = json!({"encoding":"base64","text":"private!"});
        let error = http_archive_entry(&serde_json::to_vec(&entry).unwrap(), "flow").unwrap_err();
        assert_eq!(error.message, invalid().message);
        entry["response"] = json!({"status":0});
        let rows = http_archive_entry(&serde_json::to_vec(&entry).unwrap(), "flow").unwrap();
        assert_eq!(rows[1].event.kind, NetworkEventKind::Error);
    }
}
