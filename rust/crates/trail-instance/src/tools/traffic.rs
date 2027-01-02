//! Complete app exchanges enter the same flow journal and broker as proxy requests.
//! Keep measured sizes even if the engine returned no content or only a preview.
use crate::invalid_reply;
use std::time::{Duration, SystemTime};
use trail_base::TrailResult;
use trail_diagnostics::dates;
use trail_network::{
    NetworkBodyCapture, NetworkBodySummary, NetworkEvent, NetworkFailureKind, NetworkFailureStage,
    NetworkProxyObservation, NetworkTiming, NetworkTrafficdBody,
};
use trail_tools::AppTrafficSink;

const WITHHELD: &str = "urn:trail:redacted";

#[derive(Default)]
pub struct Message {
    pub headers: std::collections::BTreeMap<String, Vec<String>>,
    pub byte_count: Option<i64>,
    pub preview: Vec<u8>,
}

impl Message {
    fn body(&self) -> TrailResult<(Option<NetworkBodySummary>, Option<NetworkTrafficdBody>)> {
        let header = |key: &str| self.headers.get(key).and_then(|v| v.first()).map(String::as_str);
        let content_type = header("content-type");
        let size = self.byte_count.unwrap_or(self.preview.len() as i64);
        if size < 0 || size < self.preview.len() as i64 || self.preview.len() > 512 * 1024 {
            return Err(invalid_reply("instance_http_body"));
        }
        if self.preview.is_empty() {
            let summary = if size > 0 {
                Some(NetworkBodySummary::new(size, 0, true, content_type.map(str::to_owned), None)?)
            } else {
                None
            };
            return Ok((summary, None));
        }
        let mut capture = NetworkBodyCapture::new(self.preview.len());
        capture.observe(&self.preview);
        let mut body = capture
            .captured_body(content_type, header("content-encoding"), header("content-disposition"), None)
            .ok_or_else(|| invalid_reply("instance_http_preview"))?;
        body.byte_count = size;
        Ok((Some(body.summary(None)?), Some(body)))
    }
}

pub struct Exchange {
    pub method: String,
    /// The engine may withhold every part of the address, including the host.
    pub url: Option<String>,
    pub status: Option<i64>,
    pub failed: bool,
    pub started: SystemTime,
    pub elapsed: Duration,
    pub request: Message,
    pub response: Message,
}

impl Exchange {
    pub fn publish(self, sink: &AppTrafficSink) -> TrailResult<()> {
        let events = self.observations()?;
        for observation in events {
            (sink.observation)(observation);
        }
        Ok(())
    }

    fn observations(self) -> TrailResult<Vec<NetworkProxyObservation>> {
        let id = uuid::Uuid::new_v4().to_string();
        let end = self.started.checked_add(self.elapsed).ok_or_else(|| invalid_reply("instance_http_time"))?;
        let end = dates::format(end);
        let (request, body) = self.request.body()?;
        let url = self.url.as_deref().unwrap_or(WITHHELD);
        let request = NetworkEvent::request(
            &id,
            dates::format(self.started),
            None,
            self.method,
            url,
            self.request.headers,
            request,
        )?;
        let mut result = vec![NetworkProxyObservation::new(request, body)];
        if let Some(status) = self.status {
            let (response, body) = self.response.body()?;
            result.push(NetworkProxyObservation::new(
                NetworkEvent::response(&id, &end, None, status, None, self.response.headers, response)?,
                body,
            ));
        }
        if self.failed || self.status.is_none() {
            result.push(
                NetworkEvent::failure(
                    &id,
                    &end,
                    None,
                    NetworkFailureStage::Unknown,
                    Some(NetworkFailureKind::Unknown),
                    None,
                    "The app did not complete this HTTP request.",
                )?
                .into(),
            );
        }
        let timing = NetworkTiming::new(Some(self.elapsed.as_secs_f64() * 1_000.0), Vec::new())?;
        result.push(NetworkEvent::timing(id, end, None, timing)?.into());
        Ok(result)
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn an_http_error_is_a_response_and_missing_content_is_not_a_zero_byte_body() {
        let flow = Exchange {
            method: "GET".into(),
            url: None,
            status: Some(409),
            failed: false,
            started: SystemTime::UNIX_EPOCH,
            elapsed: Duration::from_millis(42),
            request: Message::default(),
            response: Message { byte_count: Some(160), ..Default::default() },
        };
        let events = flow.observations().unwrap();
        assert_eq!(events.len(), 3);
        assert!(events.iter().all(|e| e.event.flow_id == events[0].event.flow_id));
        assert_eq!(events[0].event.url.as_deref(), Some(WITHHELD));
        let body = events[1].event.body.as_ref().unwrap();
        assert_eq!((body.byte_count, body.captured_byte_count, body.truncated), (160, 0, true));
        assert!(events[1].captured_body.is_none());
    }
}
