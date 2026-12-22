//! Where the daemon answers and what every request to it carries.

use std::future::Future;

use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use trail_api::ProtocolVersion;

use crate::identity::TrailClientIdentity;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonEndpoint {
    pub base_url: String,
    /// `host:port`, what the daemon accepts as `Host`.
    pub canonical_host: String,
    /// The loopback listener's credential; empty sends none.
    pub bearer_token: String,
    pub daemon_boot_id: String,
    pub process_id: i32,
    pub protocol_version: ProtocolVersion,
    /// The client's display name, sent as `X-Trail-Client-Name` on every request and upgrade made
    /// with this endpoint. `None` sends no header.
    pub client_name: Option<String>,
}

impl DaemonEndpoint {
    /// This endpoint for a client that goes by `name`.
    #[must_use]
    pub fn naming(&self, name: Option<String>) -> Self {
        Self { client_name: name, ..self.clone() }
    }

    /// The headers every REST request and WebSocket upgrade carries: the loopback credential and the
    /// client's name.
    pub fn identity_headers(&self) -> Vec<(&'static str, String)> {
        let mut headers = Vec::new();
        if !self.bearer_token.is_empty() {
            headers.push(("Authorization", format!("Bearer {}", self.bearer_token)));
        }
        if let Some(value) = client_name_header_value(self.client_name.as_deref()) {
            headers.push((CLIENT_NAME_HEADER, value));
        }
        headers
    }
}

/// `X-Trail-Client-Name`: the client's display name, UTF-8 percent-encoded (RFC 3986 unreserved
/// characters stay as they are), at most [`TrailClientIdentity::MAXIMUM_NAME_BYTES`] before encoding.
pub const CLIENT_NAME_HEADER: &str = "X-Trail-Client-Name";

pub(super) const UNRESERVED: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');

pub fn client_name_header_value(client_name: Option<&str>) -> Option<String> {
    let sanitized = TrailClientIdentity::sanitized_name(client_name?)?;
    Some(utf8_percent_encode(&sanitized, UNRESERVED).to_string())
}

tokio::task_local! {
    static CONFIRMED: bool;
}

/// Whether the person confirmed the operation in flight (CLI `--confirm`, MCP `confirm: true`). A
/// surface runs the call inside [`TrailCallConfirmation::confirmed`]; the REST client then sends
/// `Trail-Confirm: true` on that request. It does not cross `tokio::spawn`.
pub struct TrailCallConfirmation;

impl TrailCallConfirmation {
    pub const HEADER_NAME: &'static str = "Trail-Confirm";

    pub fn is_confirmed() -> bool {
        CONFIRMED.try_with(|value| *value).unwrap_or(false)
    }

    pub async fn confirmed<F: Future>(confirmed: bool, operation: F) -> F::Output {
        CONFIRMED.scope(confirmed, operation).await
    }
}
