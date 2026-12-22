//! The request and the reply of an operation, free of any transport.

use std::collections::HashMap;
use std::sync::Arc;

use serde::Serialize;
use serde_json::Value;
use trail_api::ProtocolVersion;
use trail_base::TrailError;
use trail_daemon_application::DaemonApplication;
use trail_remote::RemoteAccessService;
use trail_wire::ResponseHeaders;

/// What the operations work with.
#[derive(Clone)]
pub struct OperationServices {
    pub application: Arc<DaemonApplication>,
    /// Trail Remote's access to this daemon; `None` when it has none.
    pub remote_access: Option<Arc<RemoteAccessService>>,
}

/// One admitted request.
#[derive(Debug, Clone)]
pub struct OperationRequest {
    /// The values of the path's `{parameters}`, decoded.
    pub path: HashMap<String, String>,
    /// The query's items, decoded; the first of a repeated name.
    pub query: HashMap<String, String>,
    pub body: Vec<u8>,
    pub correlation_id: String,
    pub protocol_version: ProtocolVersion,
    /// The display name of the client, already sanitized.
    pub client_name: Option<String>,
    /// The request came through Trail Remote's listener: the daemon names that client itself,
    /// whatever it claims.
    pub through_remote: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum OperationBody {
    Empty,
    Json(Value),
    Bytes { content_type: String, data: Vec<u8> },
}

/// A successful answer. The transport adds the protocol version header to every reply.
#[derive(Debug, Clone, PartialEq)]
pub struct OperationReply {
    pub status: u16,
    /// Headers of this operation alone.
    pub headers: ResponseHeaders,
    pub body: OperationBody,
}

impl OperationReply {
    /// 200 with a JSON body.
    pub fn json(body: &impl Serialize) -> Result<Self, OperationFailure> {
        let body = serde_json::to_value(body).map_err(|_| OperationFailure::ResponseMismatch)?;
        Ok(Self { status: 200, headers: ResponseHeaders::new(), body: OperationBody::Json(body) })
    }

    /// 200 with bytes and the headers that describe them.
    pub fn bytes(content_type: impl Into<String>, headers: ResponseHeaders, data: Vec<u8>) -> Self {
        Self { status: 200, headers, body: OperationBody::Bytes { content_type: content_type.into(), data } }
    }

    /// 204.
    pub fn no_content() -> Self {
        Self { status: 204, headers: ResponseHeaders::new(), body: OperationBody::Empty }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OperationFailure {
    Trail(TrailError),
    /// The request did not decode as the operation's input.
    RequestMismatch,
    /// The answer could not be written.
    ResponseMismatch,
}

impl From<TrailError> for OperationFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

pub type OperationResult = Result<OperationReply, OperationFailure>;
