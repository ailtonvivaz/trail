//! A request passed on to another daemon and its answer as it came, whatever its status.

use std::borrow::Cow;

use bytes::Bytes;

use super::http::Transport;
use super::{DaemonWire, WireRequest};

/// One request to pass on. Its body is JSON; it carries the endpoint's own credential and client
/// name, and the confirmation of [`super::TrailCallConfirmation`].
#[derive(Debug, Clone)]
pub struct ForwardedRequest {
    pub operation: &'static str,
    pub method: &'static str,
    /// The path with its parameters filled in and encoded.
    pub path: String,
    pub query: Vec<(String, String)>,
    pub body: Option<Bytes>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForwardedAnswer {
    pub status: u16,
    /// By lowercase name.
    pub headers: Vec<(String, String)>,
    pub body: Bytes,
}

impl ForwardedAnswer {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str())
    }
}

/// Why no answer came back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ForwardFailure {
    /// Nothing reached the daemon: sending it again is safe.
    Unsent(String),
    /// The daemon may have acted on it.
    Lost(String),
}

impl DaemonWire {
    /// Sends `request` once and waits as long as the daemon takes: whoever asked has its own budget.
    pub async fn forward(&self, request: ForwardedRequest) -> Result<ForwardedAnswer, ForwardFailure> {
        let query: Vec<(&str, Option<&str>)> =
            request.query.iter().map(|(name, value)| (name.as_str(), Some(value.as_str()))).collect();
        let outgoing = WireRequest {
            operation: request.operation,
            method: request.method,
            path: Cow::Borrowed(&request.path),
            query: &query,
            long: true,
        };
        let answer = self.exchange(&outgoing, request.body).await.map_err(|failure| match failure {
            Transport::Unsent(cause) => ForwardFailure::Unsent(cause),
            Transport::Failed(cause) => ForwardFailure::Lost(cause),
            Transport::TimedOut => ForwardFailure::Lost("timed out".to_owned()),
        })?;
        let headers = answer
            .headers
            .iter()
            .filter_map(|(name, value)| Some((name.as_str().to_owned(), value.to_str().ok()?.to_owned())));
        Ok(ForwardedAnswer { status: answer.status.as_u16(), headers: headers.collect(), body: answer.body })
    }
}
