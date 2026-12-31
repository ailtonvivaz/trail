//! The headers every request carries, the values a request handler reads about its request, and
//! protocol negotiation.

use std::ops::RangeInclusive;

use hyper::header::HeaderMap;
use percent_encoding::percent_decode_str;
use trail_api::ProtocolVersion;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_remote::DaemonRemoteRequest;
use trail_runtime::SessionClientName;

use super::header_value;

/// The names of Trail's own headers.
pub struct DaemonWireHeaders;

impl DaemonWireHeaders {
    pub const PROTOCOL_VERSION: &'static str = "X-Trail-Protocol-Version";
    pub const CLIENT_NAME: &'static str = "X-Trail-Client-Name";
    pub const CONFIRM: &'static str = "Trail-Confirm";
    pub const SHUTDOWN_INTENT: &'static str = "X-Trail-Shutdown-Intent";

    /// The name the daemon shows for the client of a request (or WebSocket upgrade). Through Trail
    /// Remote's listener the daemon names the client itself, as it does its kind: the name the
    /// device paired with, kept in its pairing record and shown on the Mac when it was approved
    /// ("Ada's iPhone"), whatever the header says now. No usable name there: none (the UI says the
    /// kind). Else the sanitized header, if any.
    pub fn client_name_of(headers: &HeaderMap) -> Option<String> {
        match DaemonRemoteRequest::caller() {
            Some(caller) => {
                SessionClientName::sanitized(caller.client.as_ref().map(|client| client.device_name.as_str()))
            }
            None => Self::client_name(header_value(headers, Self::CLIENT_NAME).as_deref()),
        }
    }

    /// The display name a client sent, percent-decoded and sanitized; `None` when it sent none.
    pub fn client_name(encoded: Option<&str>) -> Option<String> {
        let encoded = encoded?;
        // A `%` that does not start two hex digits makes the whole value unreadable.
        let bytes = encoded.as_bytes();
        let well_formed = bytes.iter().enumerate().all(|(index, byte)| {
            *byte != b'%'
                || (bytes.get(index + 1).is_some_and(u8::is_ascii_hexdigit)
                    && bytes.get(index + 2).is_some_and(u8::is_ascii_hexdigit))
        });
        let decoded = if well_formed { percent_decode_str(encoded).decode_utf8().ok() } else { None };
        SessionClientName::sanitized(decoded.as_deref())
    }
}

tokio::task_local! {
    static CORRELATION_ID: String;
    static SELECTED_PROTOCOL_VERSION: ProtocolVersion;
    static CLIENT_NAME: Option<String>;
}

/// What a request handler knows about the request it serves. Set by the request guard around the
/// handler, inside the handler's own task; it does not cross a spawned task.
pub struct DaemonWireRequestContext;

impl DaemonWireRequestContext {
    pub fn correlation_id() -> Option<String> {
        CORRELATION_ID.try_with(Clone::clone).ok()
    }

    pub fn selected_protocol_version() -> Option<ProtocolVersion> {
        SELECTED_PROTOCOL_VERSION.try_with(|version| *version).ok()
    }

    pub fn client_name() -> Option<String> {
        CLIENT_NAME.try_with(Clone::clone).ok().flatten()
    }

    /// Runs `work` with the three values set.
    pub async fn scope<F: Future>(
        correlation_id: String,
        client_name: Option<String>,
        selected_protocol_version: ProtocolVersion,
        work: F,
    ) -> F::Output {
        CORRELATION_ID
            .scope(
                correlation_id,
                CLIENT_NAME.scope(client_name, SELECTED_PROTOCOL_VERSION.scope(selected_protocol_version, work)),
            )
            .await
    }
}

/// Makes the correlation id of a request.
pub trait DaemonCorrelationIdGenerating: Send + Sync {
    fn make_correlation_id(&self) -> String;
}

/// `corr-<lowercase UUID>`.
#[derive(Debug, Clone, Copy, Default)]
pub struct UuidDaemonCorrelationIdGenerator;

impl DaemonCorrelationIdGenerating for UuidDaemonCorrelationIdGenerator {
    fn make_correlation_id(&self) -> String {
        format!("corr-{}", uuid::Uuid::new_v4())
    }
}

/// The protocol versions this daemon speaks, and the check of the version a request asks for.
pub struct DaemonWireProtocol;

impl DaemonWireProtocol {
    pub const CURRENT: ProtocolVersion = ProtocolVersion::CURRENT;
    /// The loopback listener: app, command line and daemon ship together.
    pub const LOCAL_VERSIONS: RangeInclusive<ProtocolVersion> = ProtocolVersion::CURRENT..=ProtocolVersion::CURRENT;
    /// The remote listener: Trail Mobile may be older than this computer's Trail.
    pub const REMOTE_VERSIONS: RangeInclusive<ProtocolVersion> = ProtocolVersion::MINIMUM..=ProtocolVersion::CURRENT;

    pub fn current_text() -> String {
        Self::text(Self::CURRENT)
    }

    /// The version a connection speaks: the one `requested_text` names, when `accepted` has it.
    /// `invalid_argument` when the header is missing or malformed, `protocol_mismatch` for a version
    /// outside the range.
    pub fn negotiate(
        requested_text: Option<&str>,
        accepted: &RangeInclusive<ProtocolVersion>,
    ) -> TrailResult<ProtocolVersion> {
        let field = || ("field", DaemonWireHeaders::PROTOCOL_VERSION);
        let Some(requested_text) = requested_text else {
            let (key, value) = field();
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The protocol version header is required.")
                .detail(key, value));
        };
        let requested: ProtocolVersion = requested_text.parse().map_err(|_| {
            let (key, value) = field();
            TrailError::new(TrailErrorCode::InvalidArgument, "The protocol version header is invalid.")
                .detail(key, value)
        })?;
        if !accepted.contains(&requested) {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The requested protocol version is not supported.",
            )
            .detail("requested", requested_text)
            .detail("supported", Self::text(*accepted.end()))
            .detail("minimum", Self::text(*accepted.start())));
        }
        Ok(requested)
    }

    /// A channel's own check of the version its upgrade negotiated.
    pub fn require_spoken(version: ProtocolVersion, channel: &str) -> TrailResult<()> {
        if Self::REMOTE_VERSIONS.contains(&version) {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::ProtocolMismatch, format!("{channel} speaks another Trail protocol.")))
    }

    pub fn text(version: ProtocolVersion) -> String {
        format!("{}.{}", version.major, version.minor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn negotiate_locally(requested: Option<&str>) -> TrailResult<ProtocolVersion> {
        DaemonWireProtocol::negotiate(requested, &DaemonWireProtocol::LOCAL_VERSIONS)
    }

    #[test]
    fn the_current_protocol_is_zero_dot_twelve() {
        assert_eq!(DaemonWireProtocol::CURRENT, ProtocolVersion { major: 0, minor: 12 });
        assert_eq!(DaemonWireProtocol::current_text(), "0.12");
    }

    #[test]
    fn a_peer_on_any_other_version_is_refused_with_protocol_mismatch() {
        for requested in ["1.105", "0.1", "0.2", "0.4", "0.5", "0.6", "0.7", "0.8", "0.9", "0.10", "0.11", "0.0", "2.0"]
        {
            let error = negotiate_locally(Some(requested)).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::ProtocolMismatch, "{requested}");
            assert!(error.details.iter().any(|detail| detail.key == "supported" && detail.value == "0.12"));
        }
        assert!(negotiate_locally(Some("1.105")).is_err());
        assert_eq!(negotiate_locally(Some("0.12")).unwrap(), DaemonWireProtocol::CURRENT);
    }

    #[test]
    fn the_remote_listener_speaks_its_range_as_asked_and_refuses_the_versions_around_it() {
        let negotiate =
            |requested| DaemonWireProtocol::negotiate(Some(requested), &DaemonWireProtocol::REMOTE_VERSIONS);
        for requested in ["0.5", "0.6", "0.7", "0.8", "0.9", "0.10", "0.11", "0.12"] {
            assert_eq!(DaemonWireProtocol::text(negotiate(requested).unwrap()), requested);
        }
        for requested in ["0.4", "0.13", "1.5"] {
            let error = negotiate(requested).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::ProtocolMismatch, "{requested}");
            let details: Vec<_> =
                error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
            assert_eq!(details, [("requested", requested), ("supported", "0.12"), ("minimum", "0.5")]);
        }
    }

    #[test]
    fn a_missing_or_malformed_header_is_an_invalid_argument() {
        for requested in [None, Some(""), Some("1"), Some("a.b"), Some("1.2.3")] {
            assert_eq!(negotiate_locally(requested).unwrap_err().code, TrailErrorCode::InvalidArgument);
        }
    }

    #[test]
    fn only_the_current_version_is_accepted() {
        assert_eq!(negotiate_locally(Some("0.12")).unwrap(), ProtocolVersion::CURRENT);
        assert_eq!(negotiate_locally(Some("00.012")).unwrap(), ProtocolVersion::CURRENT);
        assert_eq!(negotiate_locally(Some("00.011")).unwrap_err().code, TrailErrorCode::ProtocolMismatch);
        let missing = negotiate_locally(None).unwrap_err();
        assert_eq!(missing.code, TrailErrorCode::InvalidArgument);
        assert_eq!(missing.message, "The protocol version header is required.");
        assert_eq!(missing.detail_value("field"), Some("X-Trail-Protocol-Version"));
        for invalid in ["", "0", "0.12.1", "a.b", "+0.12", "0.-5", "65536.0", "0.", ".5", "٠.٥"] {
            let error = negotiate_locally(Some(invalid)).unwrap_err();
            assert_eq!(error.message, "The protocol version header is invalid.", "{invalid}");
        }
        let mismatch = negotiate_locally(Some("1.0")).unwrap_err();
        assert_eq!(mismatch.code, TrailErrorCode::ProtocolMismatch);
        assert_eq!(mismatch.detail_value("requested"), Some("1.0"));
        assert_eq!(mismatch.detail_value("supported"), Some("0.12"));
    }

    #[test]
    fn the_client_name_is_decoded_and_sanitized() {
        assert_eq!(DaemonWireHeaders::client_name(Some("Claude%20Code")), Some("Claude Code".into()));
        assert_eq!(DaemonWireHeaders::client_name(Some("  ")), None);
        assert_eq!(DaemonWireHeaders::client_name(None), None);
        assert_eq!(DaemonWireHeaders::client_name(Some("Ada%zz")), None);
    }

    #[tokio::test]
    async fn the_context_reaches_the_work_and_nothing_outside_it() {
        assert_eq!(DaemonWireRequestContext::correlation_id(), None);
        let seen =
            DaemonWireRequestContext::scope("corr-1".into(), Some("Ada".into()), ProtocolVersion::CURRENT, async {
                (
                    DaemonWireRequestContext::correlation_id(),
                    DaemonWireRequestContext::client_name(),
                    DaemonWireRequestContext::selected_protocol_version(),
                )
            })
            .await;
        assert_eq!(seen, (Some("corr-1".into()), Some("Ada".into()), Some(ProtocolVersion::CURRENT)));
    }
}
