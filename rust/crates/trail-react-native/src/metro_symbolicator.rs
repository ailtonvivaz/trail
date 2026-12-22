use crate::log::LOG;
use crate::metro_inspector_client::{MetroHttpError, ReqwestMetroHttp, answer};
use crate::react_native_console_mapper::script_path;
use crate::react_native_models::MetroEndpoint;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;
use trail_diagnostics::{JavaScriptLogDetail, JavaScriptStackFrame, LogEntry};
use trail_logging::LogValue;

/// POST without an `Origin` (see `ReqwestMetroHttp`).
#[async_trait]
pub trait MetroHttpPosting: Send + Sync {
    /// Sends JSON; returns body and status, fails on transport failure.
    async fn post(&self, url: &str, body: Vec<u8>) -> Result<(Vec<u8>, u16), MetroHttpError>;
}

#[async_trait]
impl MetroHttpPosting for ReqwestMetroHttp {
    async fn post(&self, url: &str, body: Vec<u8>) -> Result<(Vec<u8>, u16), MetroHttpError> {
        let request = self.client()?.post(url).header("Content-Type", "application/json").body(body);
        answer(request).await
    }
}

/// Turns JavaScript stack frames (bundle URL, line, column) into the app's source files through
/// Metro's `/symbolicate`, which also marks frames outside the app's code as `collapse`.
///
/// One request carries every distinct frame of a batch, so a backfill costs one round trip.
/// When Metro cannot answer, frames keep the bundle path without its query: the entry is still
/// readable, only less precise.
#[derive(Clone)]
pub struct MetroSymbolicator {
    endpoint: MetroEndpoint,
    http: Arc<dyn MetroHttpPosting>,
}

/// A frame Metro can symbolicate: it needs the script URL and a position.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Key {
    url: String,
    line: i64,
    column: i64,
    function_name: Option<String>,
}

impl Key {
    fn of(frame: &JavaScriptStackFrame) -> Option<Self> {
        let url = frame.url.as_ref().filter(|url| url.starts_with("http"))?;
        Some(Self {
            url: url.clone(),
            line: frame.line?,
            column: frame.column?,
            function_name: frame.function_name.clone(),
        })
    }
}

#[derive(Serialize)]
struct SymbolicateRequest<'a> {
    stack: Vec<RequestFrame<'a>>,
}

#[derive(Serialize)]
struct RequestFrame<'a> {
    file: &'a str,
    #[serde(rename = "lineNumber")]
    line_number: i64,
    column: i64,
    #[serde(rename = "methodName")]
    method_name: &'a str,
}

#[derive(Deserialize)]
struct SymbolicateResponse {
    stack: Vec<ResponseFrame>,
}

#[derive(Deserialize)]
struct ResponseFrame {
    file: Option<String>,
    #[serde(rename = "lineNumber")]
    line_number: Option<i64>,
    column: Option<i64>,
    #[serde(rename = "methodName")]
    method_name: Option<String>,
    collapse: Option<bool>,
}

impl MetroSymbolicator {
    /// No system proxy; the first symbolication loads the source map, so the timeout is generous.
    pub fn new(endpoint: MetroEndpoint) -> Self {
        let timeout = Duration::from_secs(10);
        Self::with_http(endpoint, Arc::new(ReqwestMetroHttp::new(timeout, Duration::from_secs(60))))
    }

    pub fn with_http(endpoint: MetroEndpoint, http: Arc<dyn MetroHttpPosting>) -> Self {
        Self { endpoint, http }
    }

    pub async fn symbolicate(&self, entries: Vec<LogEntry>) -> Vec<LogEntry> {
        let mut seen = HashSet::new();
        let keys: Vec<Key> = entries
            .iter()
            .filter_map(|entry| entry.javascript.as_ref())
            .flat_map(|detail| detail.stack.iter())
            .filter_map(Key::of)
            .filter(|key| seen.insert(key.clone()))
            .collect();
        if keys.is_empty() {
            return entries;
        }
        let resolved = match self.resolve(&keys).await {
            Ok(resolved) => resolved,
            Err(error) => {
                LOG.debug("Metro symbolication unavailable", &[("cause", LogValue::private(&error))]);
                HashMap::new()
            }
        };
        entries
            .into_iter()
            .map(|entry| {
                let Some(detail) = &entry.javascript else { return entry };
                let stack = detail
                    .stack
                    .iter()
                    .map(|frame| {
                        Key::of(frame)
                            .and_then(|key| resolved.get(&key).cloned())
                            .unwrap_or_else(|| unresolved(frame))
                    })
                    .collect();
                let symbolicated =
                    JavaScriptLogDetail::new(detail.console_type.clone(), detail.is_exception, stack);
                entry.replacing_javascript(Some(symbolicated))
            })
            .collect()
    }

    async fn resolve(&self, keys: &[Key]) -> Result<HashMap<Key, JavaScriptStackFrame>, MetroHttpError> {
        let failed = |error: serde_json::Error| MetroHttpError(error.to_string());
        let request = SymbolicateRequest {
            stack: keys
                .iter()
                .map(|key| RequestFrame {
                    file: &key.url,
                    line_number: key.line,
                    column: key.column,
                    method_name: key.function_name.as_deref().unwrap_or(""),
                })
                .collect(),
        };
        let body = serde_json::to_vec(&request).map_err(failed)?;
        let (data, status) = self.http.post(&self.endpoint.url("symbolicate"), body).await?;
        if status != 200 {
            return Err(MetroHttpError(format!("bad server response {status}")));
        }
        let response: SymbolicateResponse = serde_json::from_slice(&data).map_err(failed)?;
        // Metro answers frame for frame, in order.
        if response.stack.len() != keys.len() {
            return Err(MetroHttpError("cannot parse response: frame count differs".into()));
        }
        Ok(keys
            .iter()
            .zip(response.stack)
            .map(|(key, frame)| {
                let source = JavaScriptStackFrame::new(
                    frame.method_name.or_else(|| key.function_name.clone()),
                    Some(frame.file.unwrap_or_else(|| script_path(&key.url))),
                    Some(frame.line_number.unwrap_or(key.line)),
                    Some(frame.column.unwrap_or(key.column)),
                    frame.collapse.unwrap_or(false),
                );
                (key.clone(), source)
            })
            .collect())
    }
}

fn unresolved(frame: &JavaScriptStackFrame) -> JavaScriptStackFrame {
    JavaScriptStackFrame::new(
        frame.function_name.clone(),
        frame.url.as_deref().map(script_path),
        frame.line,
        frame.column,
        frame.is_internal,
    )
}
