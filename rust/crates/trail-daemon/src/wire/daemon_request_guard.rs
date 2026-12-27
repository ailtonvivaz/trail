//! The gate in front of every route: the exact loopback host, no web origin, the bearer token and
//! the protocol version, checked before any handler runs. It names the request with a correlation
//! id and hands the handler its context.

use std::ops::RangeInclusive;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::{Response, StatusCode};
use trail_api::ProtocolVersion;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{LogValue, Logger};
use trail_remote::DaemonRemoteRequest;

use super::{
    DaemonCorrelationIdGenerating, DaemonWireBody, DaemonWireHeaders, DaemonWireProtocol, DaemonWireRequestContext,
    DaemonWireResponse, UuidDaemonCorrelationIdGenerator, wire_json,
};
use crate::infrastructure::{
    DaemonBearerToken, DaemonRequestRejection, DaemonRequestSecurityPolicy, RemoteRequestSecurityPolicy,
    WebMirrorRequestSecurityPolicy,
};

/// The body sent when even the error envelope could not be written.
const FALLBACK_ERROR_JSON: &str = r#"{"ok":false,"error":{"code":"internal","message":"The daemon could not encode its error response.","retryable":false,"correlationId":"wire-fallback","details":[],"causes":["internal"]}}"#;

/// What went wrong around a handler, as the guard turns it into a response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonHandlerFailure {
    Trail(TrailError),
    Cancelled,
    /// The request did not decode as the operation's input.
    RequestMismatch,
    /// The handler's output could not be written for this request.
    ResponseMismatch,
}

impl From<TrailError> for DaemonHandlerFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

struct GuardState {
    bearer_token: DaemonBearerToken,
    policy: Option<DaemonRequestSecurityPolicy>,
}

/// Which listener the guard stands in front of.
enum GuardPolicy {
    Loopback(Mutex<GuardState>),
    /// The remote listener: the remote policy replaces the loopback host and token checks.
    Remote(RemoteRequestSecurityPolicy),
    /// The web mirror's listener: its own host and origin instead of a token.
    WebMirror(WebMirrorRequestSecurityPolicy),
}

pub struct DaemonRequestGuard {
    policy: GuardPolicy,
    correlation_generator: Arc<dyn DaemonCorrelationIdGenerating>,
    logger: Logger,
}

impl DaemonRequestGuard {
    pub fn new(bearer_token: DaemonBearerToken, logger: Logger) -> Self {
        Self::with_generator(bearer_token, logger, Arc::new(UuidDaemonCorrelationIdGenerator))
    }

    pub fn with_generator(
        bearer_token: DaemonBearerToken,
        logger: Logger,
        correlation_generator: Arc<dyn DaemonCorrelationIdGenerating>,
    ) -> Self {
        let policy = GuardPolicy::Loopback(Mutex::new(GuardState { bearer_token, policy: None }));
        Self { policy, correlation_generator, logger }
    }

    /// A guard already configured with `policy`.
    pub fn with_policy(
        policy: DaemonRequestSecurityPolicy,
        logger: Logger,
        correlation_generator: Arc<dyn DaemonCorrelationIdGenerating>,
    ) -> Self {
        let state = GuardState { bearer_token: policy.bearer_token.clone(), policy: Some(policy) };
        Self { policy: GuardPolicy::Loopback(Mutex::new(state)), correlation_generator, logger }
    }

    /// The guard of the remote listener.
    pub fn remote(policy: RemoteRequestSecurityPolicy, logger: Logger) -> Self {
        let correlation_generator = Arc::new(UuidDaemonCorrelationIdGenerator);
        Self { policy: GuardPolicy::Remote(policy), correlation_generator, logger }
    }

    /// The guard of the web mirror's listener.
    pub fn web_mirror(policy: WebMirrorRequestSecurityPolicy, logger: Logger) -> Self {
        let correlation_generator = Arc::new(UuidDaemonCorrelationIdGenerator);
        Self { policy: GuardPolicy::WebMirror(policy), correlation_generator, logger }
    }

    /// The loopback listener's state; the other listeners have none to configure.
    fn loopback(&self) -> TrailResult<MutexGuard<'_, GuardState>> {
        match &self.policy {
            GuardPolicy::Loopback(state) => Ok(state.lock().unwrap_or_else(PoisonError::into_inner)),
            GuardPolicy::Remote(_) | GuardPolicy::WebMirror(_) => {
                Err(TrailError::new(TrailErrorCode::Internal, "This listener's guard has no loopback policy."))
            }
        }
    }

    /// The protocol versions this guard's listener speaks.
    fn accepted_versions(&self) -> RangeInclusive<ProtocolVersion> {
        match &self.policy {
            GuardPolicy::Loopback(_) | GuardPolicy::WebMirror(_) => DaemonWireProtocol::LOCAL_VERSIONS,
            GuardPolicy::Remote(_) => DaemonWireProtocol::REMOTE_VERSIONS,
        }
    }

    /// The version a refusal answers in. A client checks the version before it reads the error, so
    /// an older Trail Mobile that was forgotten must hear `unauthenticated` in the version it asked
    /// for.
    fn refusal_version(&self, headers: &HeaderMap) -> ProtocolVersion {
        let requested = header_value(headers, DaemonWireHeaders::PROTOCOL_VERSION);
        DaemonWireProtocol::negotiate(requested.as_deref(), &self.accepted_versions()).unwrap_or_else(|error| {
            // The refusal itself is already logged with its code; this one only picks the header.
            self.logger.debug(
                "Refusing in the daemon's own protocol version",
                &[("error.code", LogValue::public(error.code))],
            );
            ProtocolVersion::CURRENT
        })
    }

    /// Accepts requests for `127.0.0.1:<listening_port>` from now on.
    pub fn configure(&self, listening_port: i64) -> TrailResult<()> {
        if !(1..=65_535).contains(&listening_port) {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The daemon listener did not provide a valid loopback port.",
            )
            .retryable(true));
        }
        let expected_host = format!("127.0.0.1:{listening_port}");
        let mut state = self.loopback()?;
        if let Some(policy) = &state.policy {
            if policy.expected_host != expected_host {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The daemon request guard was configured for a different listener.",
                )
                .retryable(true));
            }
            return Ok(());
        }
        let bearer_token = state.bearer_token.clone();
        state.policy = Some(DaemonRequestSecurityPolicy::new(expected_host, bearer_token));
        Ok(())
    }

    fn validate(&self, host: Option<&str>, origin: Option<&str>, authorization: Option<&str>) -> TrailResult<()> {
        let policy = self.loopback()?.policy.clone();
        let Some(policy) = policy else {
            return Err(TrailError::new(
                TrailErrorCode::DaemonUnavailable,
                "The daemon listener is not ready to accept requests.",
            )
            .retryable(true));
        };
        policy.validate(host, origin, authorization).map_err(|rejection| match rejection {
            DaemonRequestRejection::Unauthenticated => {
                TrailError::new(TrailErrorCode::Unauthenticated, "Authentication is required.")
            }
            DaemonRequestRejection::ForbiddenHost | DaemonRequestRejection::ForbiddenOrigin => {
                TrailError::new(TrailErrorCode::Forbidden, "The request is not allowed.")
            }
        })
    }

    pub fn authorize_values(
        &self,
        host: Option<&str>,
        origin: Option<&str>,
        authorization: Option<&str>,
        requested_protocol_version: Option<&str>,
    ) -> TrailResult<ProtocolVersion> {
        self.validate(host, origin, authorization)?;
        DaemonWireProtocol::negotiate(requested_protocol_version, &self.accepted_versions())
    }

    /// [`Self::authorize`] for any listener. `operation_id` names a REST operation; `None` for a
    /// WebSocket upgrade, which the remote and web mirror policies decide by its path.
    pub fn authorize_request(
        &self,
        headers: &HeaderMap,
        operation_id: Option<&str>,
        path: &str,
    ) -> TrailResult<ProtocolVersion> {
        let origin = header_value(headers, header::ORIGIN.as_str());
        match &self.policy {
            GuardPolicy::Loopback(_) => return self.authorize(headers),
            GuardPolicy::Remote(policy) => {
                policy.validate(origin.as_deref(), operation_id, path, DaemonRemoteRequest::caller().as_ref())?;
            }
            GuardPolicy::WebMirror(policy) => {
                let host = header_value(headers, header::HOST.as_str());
                policy.validate(host.as_deref(), origin.as_deref(), operation_id, path)?;
            }
        }
        DaemonWireProtocol::negotiate(
            header_value(headers, DaemonWireHeaders::PROTOCOL_VERSION).as_deref(),
            &self.accepted_versions(),
        )
    }

    /// Checks a request's host, origin, token and protocol version. The host is the first `Host`
    /// field, which names the request's authority; the other fields read all their values joined.
    pub fn authorize(&self, headers: &HeaderMap) -> TrailResult<ProtocolVersion> {
        let host = headers.get(header::HOST).map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned());
        self.authorize_values(
            host.as_deref(),
            header_value(headers, header::ORIGIN.as_str()).as_deref(),
            header_value(headers, header::AUTHORIZATION.as_str()).as_deref(),
            header_value(headers, DaemonWireHeaders::PROTOCOL_VERSION).as_deref(),
        )
    }

    /// Authorizes the request, then runs `next` with the request's context; any failure becomes
    /// the error envelope.
    pub async fn intercept<F>(&self, headers: &HeaderMap, operation_id: &str, next: F) -> DaemonWireResponse
    where
        F: Future<Output = Result<DaemonWireResponse, DaemonHandlerFailure>>,
    {
        let correlation_id = self.correlation_generator.make_correlation_id();
        let selected = match self.authorize_request(headers, Some(operation_id), "") {
            Ok(selected) => selected,
            Err(error) => {
                let normalized = normalize_server_error(DaemonHandlerFailure::Trail(error));
                self.logger.debug(
                    "REST request rejected at the daemon wire boundary",
                    &[
                        ("operation", LogValue::id(operation_id)),
                        ("cid", LogValue::id(&correlation_id)),
                        ("error.code", LogValue::public(normalized.code)),
                    ],
                );
                return self.encoded_error_response(&normalized, &correlation_id, self.refusal_version(headers));
            }
        };
        let client_name = DaemonWireHeaders::client_name_of(headers);
        let outcome = DaemonWireRequestContext::scope(correlation_id.clone(), client_name, selected, next).await;
        match outcome {
            Ok(response) => response,
            Err(failure) => {
                let failure_type = failure_type(&failure);
                let normalized = normalize_server_error(failure);
                self.logger.debug(
                    "REST request failed at the daemon wire boundary",
                    &[
                        ("operation", LogValue::id(operation_id)),
                        ("cid", LogValue::id(&correlation_id)),
                        ("error.code", LogValue::public(normalized.code)),
                        ("error.type", LogValue::public(failure_type)),
                    ],
                );
                self.encoded_error_response(&normalized, &correlation_id, selected)
            }
        }
    }

    /// The error envelope, compact, with `application/json` and the protocol header.
    fn encoded_error_response(
        &self,
        error: &TrailError,
        correlation_id: &str,
        protocol_version: ProtocolVersion,
    ) -> DaemonWireResponse {
        let mapped = trail_wire::wire_error(error, correlation_id);
        let (status, body) = match wire_json(&mapped.envelope) {
            Ok(text) => (StatusCode::from_u16(mapped.status_code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR), text),
            Err(error) => {
                self.logger.error(
                    "Failed to encode the daemon error envelope",
                    &[("cid", LogValue::id(correlation_id)), ("error.type", LogValue::error_type(&error))],
                );
                (StatusCode::INTERNAL_SERVER_ERROR, FALLBACK_ERROR_JSON.to_owned())
            }
        };
        let mut response = Response::new(DaemonWireBody::from_bytes(body));
        *response.status_mut() = status;
        response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
        response.headers_mut().insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(protocol_version));
        response
    }
}

/// The protocol header's value for `version`.
pub fn protocol_header(version: ProtocolVersion) -> HeaderValue {
    HeaderValue::from_str(&DaemonWireProtocol::text(version))
        .expect("two decimal u16 values separated by a dot form a valid HTTP header value")
}

fn failure_type(failure: &DaemonHandlerFailure) -> &'static str {
    match failure {
        DaemonHandlerFailure::Trail(_) => "TrailError",
        DaemonHandlerFailure::Cancelled => "CancellationError",
        DaemonHandlerFailure::RequestMismatch | DaemonHandlerFailure::ResponseMismatch => "ServerError",
    }
}

/// The value of `name` in `headers`, several values joined by `, ` as one field.
pub fn header_value(headers: &HeaderMap, name: &str) -> Option<String> {
    let values: Vec<String> =
        headers.get_all(name).iter().map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned()).collect();
    if values.is_empty() { None } else { Some(values.join(", ")) }
}

fn normalize_server_error(failure: DaemonHandlerFailure) -> TrailError {
    match failure {
        DaemonHandlerFailure::Trail(error) => error,
        DaemonHandlerFailure::Cancelled => {
            TrailError::new(TrailErrorCode::Cancelled, "The daemon operation was cancelled.")
        }
        DaemonHandlerFailure::RequestMismatch => {
            TrailError::new(TrailErrorCode::InvalidArgument, "The request did not match the Trail protocol.")
        }
        DaemonHandlerFailure::ResponseMismatch => {
            TrailError::new(TrailErrorCode::Internal, "The daemon could not process the request.")
                .cause(TrailErrorCode::Internal)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_guard_applies_the_exact_host_no_origin_the_bearer_token_and_version_negotiation() {
        let token = DaemonBearerToken::generate().unwrap();
        let authorization = format!("Bearer {}", token.raw_value());
        let guard = DaemonRequestGuard::with_policy(
            DaemonRequestSecurityPolicy::new("127.0.0.1:49152", token),
            Logger::new(trail_logging::Area::Daemon, "request-guard"),
            Arc::new(UuidDaemonCorrelationIdGenerator),
        );
        let current = DaemonWireProtocol::text(ProtocolVersion::CURRENT);
        let authorize = |host: &str, origin: Option<&str>, authorization: &str| {
            guard.authorize_values(Some(host), origin, Some(authorization), Some(&current))
        };
        assert_eq!(authorize("127.0.0.1:49152", None, &authorization), Ok(ProtocolVersion::CURRENT));
        assert_eq!(authorize("localhost:49152", None, &authorization).unwrap_err().code, TrailErrorCode::Forbidden);
        assert_eq!(authorize("127.0.0.1:49152", Some(""), &authorization).unwrap_err().code, TrailErrorCode::Forbidden);
        assert_eq!(
            authorize("127.0.0.1:49152", None, "Bearer wrong").unwrap_err().code,
            TrailErrorCode::Unauthenticated
        );
    }

    #[test]
    fn the_first_host_field_is_the_requests_authority() {
        let token = DaemonBearerToken::generate().unwrap();
        let authorization = HeaderValue::from_str(&format!("Bearer {}", token.raw_value())).unwrap();
        let guard = DaemonRequestGuard::with_policy(
            DaemonRequestSecurityPolicy::new("127.0.0.1:49152", token),
            Logger::new(trail_logging::Area::Daemon, "request-guard"),
            Arc::new(UuidDaemonCorrelationIdGenerator),
        );
        let headers = |hosts: &[&'static str]| {
            let mut headers = HeaderMap::new();
            for host in hosts {
                headers.append(header::HOST, HeaderValue::from_static(host));
            }
            headers.insert(header::AUTHORIZATION, authorization.clone());
            headers.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(ProtocolVersion::CURRENT));
            headers
        };
        assert_eq!(guard.authorize(&headers(&["127.0.0.1:49152", "example.com"])), Ok(ProtocolVersion::CURRENT));
        let refused = guard.authorize(&headers(&["example.com", "127.0.0.1:49152"])).unwrap_err();
        assert_eq!(refused.code, TrailErrorCode::Forbidden);
        assert_eq!(guard.authorize(&headers(&[])).unwrap_err().code, TrailErrorCode::Forbidden);
    }

    #[test]
    fn a_guard_without_a_listener_refuses_as_not_ready() {
        let guard = DaemonRequestGuard::new(
            DaemonBearerToken::generate().unwrap(),
            Logger::new(trail_logging::Area::Daemon, "request-guard"),
        );
        let refused = guard.authorize_values(Some("127.0.0.1:49152"), None, None, None).unwrap_err();
        assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
        assert!(refused.retryable);
        assert_eq!(guard.configure(0).unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
        guard.configure(49_152).unwrap();
        assert_eq!(
            guard.configure(49_153).unwrap_err().message,
            "The daemon request guard was configured for a different listener."
        );
    }
}
