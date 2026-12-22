//! Admission of every REST request and WebSocket upgrade, in the order the Swift daemon checks:
//! Host, Origin, bearer token, protocol version. Only a loopback request addressed to this
//! listener, from no browser origin, with this boot's token and the same protocol gets through.

use crate::error::{ApiError, PROTOCOL_HEADER};
use crate::state::AppState;
use axum::extract::{Request, State};
use axum::http::HeaderValue;
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use trail_api::{ErrorCode, ProtocolVersion, TrailError};

/// What the guard learned about the caller, for handlers.
#[derive(Debug, Clone, Default)]
pub struct Caller {
    /// `X-Trail-Client-Name`, percent-decoded and sanitized; never required.
    pub client_name: Option<String>,
    /// `Trail-Confirm: true`: the person confirmed the effect.
    pub confirmed: bool,
}

pub async fn admit(State(state): State<AppState>, mut request: Request, next: Next) -> Response {
    if let Err(error) = check(&state, &request) {
        return error.into_response();
    }
    let headers = request.headers();
    let caller = Caller {
        client_name: headers
            .get("x-trail-client-name")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| percent_encoding::percent_decode_str(v).decode_utf8().ok())
            .and_then(|v| sanitize_client_name(&v)),
        confirmed: headers.get("trail-confirm").map(|v| v.as_bytes() == b"true").unwrap_or(false),
    };
    request.extensions_mut().insert(caller);
    let mut response = next.run(request).await;
    if let Ok(value) = HeaderValue::from_str(&ProtocolVersion::CURRENT.to_string()) {
        response.headers_mut().insert(PROTOCOL_HEADER, value);
    }
    response
}

fn check(state: &AppState, request: &Request) -> Result<(), ApiError> {
    let Some(port) = state.port() else {
        return Err(ApiError(
            TrailError::new(ErrorCode::DaemonUnavailable, "The daemon listener is not ready to accepting requests.")
                .retryable(true),
        ));
    };
    let headers = request.headers();
    let host = headers.get(axum::http::header::HOST).and_then(|v| v.to_str().ok());
    if host != Some(format!("127.0.0.1:{port}").as_str()) || headers.contains_key(axum::http::header::ORIGIN) {
        return Err(ApiError::new(ErrorCode::Forbidden, "The request is not allowed."));
    }
    let authorized = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.as_bytes().strip_prefix(b"Bearer "))
        .map(|candidate| {
            // The length is public; the content is compared in constant time.
            candidate.len() == 64 && trail_host::token::constant_time_equal(candidate, state.token().as_bytes())
        })
        .unwrap_or(false);
    if !authorized {
        return Err(ApiError::new(ErrorCode::Unauthenticated, "Authentication is required."));
    }
    let Some(raw) = headers.get(PROTOCOL_HEADER) else {
        return Err(ApiError(
            TrailError::new(ErrorCode::InvalidArgument, "The protocol version header is required.")
                .detail("field", "X-Trail-Protocol-Version"),
        ));
    };
    let requested_text = raw.to_str().unwrap_or_default().to_string();
    let requested: ProtocolVersion = requested_text.parse().ok().ok_or_else(|| {
        ApiError(
            TrailError::new(ErrorCode::InvalidArgument, "The protocol version header is invalid.")
                .detail("field", "X-Trail-Protocol-Version"),
        )
    })?;
    if requested != ProtocolVersion::CURRENT {
        return Err(ApiError(
            TrailError::new(ErrorCode::ProtocolMismatch, "The requested protocol version is not supported.")
                .detail("requested", requested_text)
                .detail("supported", ProtocolVersion::CURRENT.to_string()),
        ));
    }
    Ok(())
}

/// Drops control characters, trims, and keeps at most 64 UTF-8 bytes without splitting a
/// character; nothing left → none.
pub fn sanitize_client_name(raw: &str) -> Option<String> {
    let cleaned: String = raw.chars().filter(|c| !c.is_control()).collect();
    let mut name = String::new();
    for character in cleaned.trim().chars() {
        if name.len() + character.len_utf8() > 64 {
            break;
        }
        name.push(character);
    }
    (!name.is_empty()).then_some(name)
}
