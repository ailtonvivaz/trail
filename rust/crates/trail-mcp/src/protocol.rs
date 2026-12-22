//! JSON-RPC 2.0 as MCP uses it over stdio: one message per line.

use serde_json::{Map, Value, json};

pub const SUPPORTED_PROTOCOL_VERSIONS: [&str; 4] =
    ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
pub const LATEST_PROTOCOL_VERSION: &str = SUPPORTED_PROTOCOL_VERSIONS[0];

/// The client's version when Trail speaks it, else the newest Trail speaks.
pub fn negotiate(requested: &str) -> &str {
    if SUPPORTED_PROTOCOL_VERSIONS.contains(&requested) {
        requested
    } else {
        LATEST_PROTOCOL_VERSION
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum RequestId {
    Number(i64),
    Text(String),
}

impl RequestId {
    pub fn from_value(value: &Value) -> Option<Self> {
        match value {
            Value::String(text) => Some(Self::Text(text.clone())),
            Value::Number(number) => number.as_i64().map(Self::Number),
            _ => None,
        }
    }

    pub fn to_value(&self) -> Value {
        match self {
            Self::Number(number) => (*number).into(),
            Self::Text(text) => text.clone().into(),
        }
    }

    /// The id of an error that answers no request Trail could read.
    pub fn random() -> Self {
        Self::Text(uuid::Uuid::new_v4().to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RpcError {
    pub code: i32,
    pub message: String,
    pub detail: Option<String>,
}

impl RpcError {
    fn detailed(code: i32, title: &str, detail: impl Into<String>) -> Self {
        let detail = detail.into();
        Self {
            code,
            message: format!("{title}: {detail}"),
            detail: Some(detail),
        }
    }

    pub fn parse(detail: impl Into<String>) -> Self {
        Self::detailed(-32700, "Parse error: Invalid JSON", detail)
    }

    pub fn invalid_request(detail: impl Into<String>) -> Self {
        Self::detailed(-32600, "Invalid Request", detail)
    }

    pub fn method_not_found(detail: impl Into<String>) -> Self {
        Self::detailed(-32601, "Method not found", detail)
    }

    pub fn invalid_params(detail: impl Into<String>) -> Self {
        Self::detailed(-32602, "Invalid params", detail)
    }

    pub fn internal(detail: impl Into<String>) -> Self {
        Self::detailed(-32603, "Internal error", detail)
    }

    pub fn server(code: i32, message: &str) -> Self {
        Self {
            code,
            message: format!("Server error: {message}"),
            detail: None,
        }
    }

    fn to_value(&self) -> Value {
        let mut error = json!({ "code": self.code, "message": self.message });
        if let (Some(detail), Some(fields)) = (&self.detail, error.as_object_mut()) {
            fields.insert("data".into(), json!({ "detail": detail }));
        }
        error
    }
}

/// One message from the client.
#[derive(Debug, Clone, PartialEq)]
pub enum Incoming {
    Request {
        id: RequestId,
        method: String,
        params: Map<String, Value>,
    },
    Notification {
        method: String,
        params: Map<String, Value>,
    },
    /// The client's answer to a request of the server: the result, or its error message.
    Response {
        id: RequestId,
        outcome: Result<Value, String>,
    },
    /// Not a message: answered with a parse error.
    Invalid { id: Option<RequestId> },
}

/// Reads one JSON value as a message.
pub fn classify(value: Value) -> Incoming {
    let Value::Object(mut object) = value else {
        return Incoming::Invalid { id: None };
    };
    let id = object.get("id").and_then(RequestId::from_value);
    if object.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
        return Incoming::Invalid { id };
    }
    let method = object
        .get("method")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let params = match object.remove("params") {
        Some(Value::Object(params)) => params,
        None | Some(Value::Null) => Map::new(),
        Some(_) => return Incoming::Invalid { id },
    };
    match (method, id) {
        (Some(method), Some(id)) => Incoming::Request { id, method, params },
        (Some(method), None) if !object.contains_key("id") => {
            Incoming::Notification { method, params }
        }
        (None, Some(id)) => {
            if let Some(error) = object.get("error") {
                let message = error
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                Incoming::Response {
                    id,
                    outcome: Err(message),
                }
            } else if let Some(result) = object.remove("result") {
                Incoming::Response {
                    id,
                    outcome: Ok(result),
                }
            } else {
                Incoming::Invalid { id: Some(id) }
            }
        }
        (_, id) => Incoming::Invalid { id },
    }
}

pub fn response(id: &RequestId, outcome: Result<Value, RpcError>) -> Value {
    match outcome {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id.to_value(), "result": result }),
        Err(error) => json!({ "jsonrpc": "2.0", "id": id.to_value(), "error": error.to_value() }),
    }
}

pub fn notification(method: &str, params: Option<Value>) -> Value {
    match params {
        Some(params) => json!({ "jsonrpc": "2.0", "method": method, "params": params }),
        None => json!({ "jsonrpc": "2.0", "method": method }),
    }
}

pub fn request(id: &RequestId, method: &str, params: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id.to_value(), "method": method, "params": params })
}
