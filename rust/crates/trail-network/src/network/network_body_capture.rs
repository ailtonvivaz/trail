//! Keeping a bounded prefix of a body as it streams through, with what its headers say about it.

use std::collections::HashMap;

use trail_base::TrailResult;

use crate::support::text::{contains_control, trimmed};
use crate::support::url_components::{UrlComponents, removing_percent_encoding};
use crate::tools::network_event_models::{NetworkBodyReference, NetworkBodySummary, NetworkEvent};

pub struct NetworkTrafficLimits;

impl NetworkTrafficLimits {
    pub const MAXIMUM_CAPTURED_BODY_BYTES: usize = 10 * 1_024 * 1_024;
}

/// The retained prefix of one body and its metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkTrafficdBody {
    pub data: Vec<u8>,
    pub byte_count: i64,
    pub content_type: Option<String>,
    pub media_type: Option<String>,
    pub charset: Option<String>,
    pub content_encoding: Option<String>,
    pub filename: Option<String>,
}

impl NetworkTrafficdBody {
    pub fn summary(&self, reference: Option<NetworkBodyReference>) -> TrailResult<NetworkBodySummary> {
        let captured = self.data.len() as i64;
        NetworkBodySummary::new(
            self.byte_count,
            captured,
            captured < self.byte_count,
            self.content_type.clone(),
            reference,
        )
    }
}

/// One event on its way to storage, with the body bytes it refers to.
#[derive(Debug, Clone, PartialEq)]
pub struct NetworkProxyObservation {
    pub event: NetworkEvent,
    pub captured_body: Option<NetworkTrafficdBody>,
}

impl NetworkProxyObservation {
    pub fn new(event: NetworkEvent, captured_body: Option<NetworkTrafficdBody>) -> Self {
        Self { event, captured_body }
    }
}

impl From<NetworkEvent> for NetworkProxyObservation {
    fn from(event: NetworkEvent) -> Self {
        Self { event, captured_body: None }
    }
}

/// Counts every byte of a body and keeps the first `maximum_captured_bytes` of them.
#[derive(Debug, Clone)]
pub struct NetworkBodyCapture {
    byte_count: i64,
    prefix: Vec<u8>,
    maximum_captured_bytes: usize,
}

impl Default for NetworkBodyCapture {
    fn default() -> Self {
        Self::new(NetworkTrafficLimits::MAXIMUM_CAPTURED_BODY_BYTES)
    }
}

impl NetworkBodyCapture {
    pub fn new(maximum_captured_bytes: usize) -> Self {
        Self {
            byte_count: 0,
            prefix: Vec::with_capacity(maximum_captured_bytes.min(64 * 1_024)),
            maximum_captured_bytes,
        }
    }

    pub fn byte_count(&self) -> i64 {
        self.byte_count
    }

    pub fn prefix(&self) -> &[u8] {
        &self.prefix
    }

    pub fn maximum_captured_bytes(&self) -> usize {
        self.maximum_captured_bytes
    }

    pub fn observe(&mut self, bytes: &[u8]) {
        let readable = bytes.len();
        self.byte_count = self.byte_count.saturating_add(i64::try_from(readable).unwrap_or(i64::MAX));
        let remaining = self.maximum_captured_bytes.saturating_sub(self.prefix.len());
        if remaining == 0 || readable == 0 {
            return;
        }
        let captured = remaining.min(readable);
        self.prefix.extend_from_slice(&bytes[..captured]);
    }

    pub fn summary(&self, content_type: Option<&str>) -> TrailResult<Option<NetworkBodySummary>> {
        self.captured_body(content_type, None, None, None).map(|body| body.summary(None)).transpose()
    }

    pub fn captured_body(
        &self,
        content_type: Option<&str>,
        content_encoding: Option<&str>,
        content_disposition: Option<&str>,
        url: Option<&str>,
    ) -> Option<NetworkTrafficdBody> {
        if self.byte_count <= 0 {
            return None;
        }
        let (media_type, charset) = content_type_metadata(content_type);
        Some(NetworkTrafficdBody {
            data: self.prefix.clone(),
            byte_count: self.byte_count,
            content_type: bounded(content_type, 1_024),
            media_type,
            charset,
            content_encoding: bounded(content_encoding, 256),
            filename: bounded(filename(content_disposition).or_else(|| filename_of_url(url)).as_deref(), 4_096),
        })
    }
}

fn content_type_metadata(content_type: Option<&str>) -> (Option<String>, Option<String>) {
    let parts = header_parts(content_type);
    let media_type = bounded(parts.first().map(|part| part.to_lowercase()).as_deref(), 1_024);
    let parameters = header_parameters(parts.iter().skip(1));
    (media_type, bounded(parameters.get("charset").map(|charset| charset.to_lowercase()).as_deref(), 256))
}

fn filename(content_disposition: Option<&str>) -> Option<String> {
    let parameters = header_parameters(header_parts(content_disposition).iter().skip(1));
    if let Some(encoded) = parameters.get("filename*") {
        let value = encoded.splitn(3, '\'').last().unwrap_or(encoded);
        return Some(removing_percent_encoding(value).unwrap_or_else(|| value.to_owned()));
    }
    parameters.get("filename").cloned()
}

fn filename_of_url(url: Option<&str>) -> Option<String> {
    let components = UrlComponents::parse(url?)?;
    let last = components.percent_encoded_path.split('/').filter(|segment| !segment.is_empty()).last()?;
    Some(removing_percent_encoding(last).unwrap_or_else(|| last.to_owned()))
}

fn header_parameters<'a>(parts: impl Iterator<Item = &'a String>) -> HashMap<String, String> {
    let mut parameters = HashMap::new();
    for part in parts {
        let Some(separator) = part.find('=') else { continue };
        let name = trimmed(&part[..separator]).to_lowercase();
        let mut value = trimmed(&part[separator + 1..]).to_owned();
        if value.chars().count() >= 2 && value.starts_with('"') && value.ends_with('"') {
            value = value[1..value.len() - 1].replace("\\\"", "\"");
        }
        if !name.is_empty() && !value.is_empty() && !parameters.contains_key(&name) {
            parameters.insert(name, value);
        }
    }
    parameters
}

fn header_parts(value: Option<&str>) -> Vec<String> {
    let Some(value) = value else { return Vec::new() };
    let mut result = Vec::new();
    let mut current = String::new();
    let mut quoted = false;
    let mut escaped = false;
    for character in value.chars() {
        if escaped {
            current.push(character);
            escaped = false;
        } else if character == '\\' && quoted {
            current.push(character);
            escaped = true;
        } else if character == '"' {
            quoted = !quoted;
            current.push(character);
        } else if character == ';' && !quoted {
            if let Some(part) = non_empty_trimmed(&current) {
                result.push(part);
            }
            current.clear();
        } else {
            current.push(character);
        }
    }
    if let Some(part) = non_empty_trimmed(&current) {
        result.push(part);
    }
    result
}

fn non_empty_trimmed(value: &str) -> Option<String> {
    let value = trimmed(value);
    (!value.is_empty()).then(|| value.to_owned())
}

fn bounded(value: Option<&str>, maximum_bytes: usize) -> Option<String> {
    let value = non_empty_trimmed(value?)?;
    (value.len() <= maximum_bytes && !contains_control(&value)).then_some(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn body_observation_keeps_a_10_mb_prefix_without_truncating_forwarded_accounting() {
        let limit = NetworkTrafficLimits::MAXIMUM_CAPTURED_BODY_BYTES;
        let mut capture = NetworkBodyCapture::default();
        let buffer = vec![0x41u8; limit + 257];
        capture.observe(&buffer);
        let summary = capture.summary(Some("application/octet-stream")).unwrap().unwrap();
        assert_eq!(summary.byte_count, (limit + 257) as i64);
        assert_eq!(summary.captured_byte_count, limit as i64);
        assert!(summary.truncated);
        assert_eq!(capture.prefix().len(), limit);
        assert_eq!(buffer.len(), limit + 257);
    }

    #[test]
    fn body_metadata_is_normalized_and_falls_back_to_the_request_url_filename() {
        let mut capture = NetworkBodyCapture::default();
        capture.observe(&[0x41]);

        let from_url = capture
            .captured_body(
                Some("Application/JSON; Charset=\"UTF-8\""),
                Some(" gzip "),
                None,
                Some("https://example.test/assets/report%20final.json"),
            )
            .unwrap();
        assert_eq!(from_url.media_type.as_deref(), Some("application/json"));
        assert_eq!(from_url.charset.as_deref(), Some("utf-8"));
        assert_eq!(from_url.content_encoding.as_deref(), Some("gzip"));
        assert_eq!(from_url.filename.as_deref(), Some("report final.json"));

        let from_disposition = capture
            .captured_body(
                Some("text/plain"),
                None,
                Some("attachment; filename*=UTF-8''preferred%20name.txt"),
                Some("https://example.test/fallback.txt"),
            )
            .unwrap();
        assert_eq!(from_disposition.filename.as_deref(), Some("preferred name.txt"));

        let oversized = "x".repeat(1_025);
        let hostile = capture
            .captured_body(Some(&oversized), Some("gzip\nforged"), Some("attachment; filename=bad\nname.txt"), None)
            .unwrap();
        assert_eq!(hostile.content_type, None);
        assert_eq!(hostile.content_encoding, None);
        assert_eq!(hostile.filename, None);
    }

    #[test]
    fn an_empty_body_has_no_capture() {
        let capture = NetworkBodyCapture::default();
        assert_eq!(capture.captured_body(Some("text/plain"), None, None, None), None);
        assert_eq!(capture.summary(None).unwrap(), None);
    }
}
