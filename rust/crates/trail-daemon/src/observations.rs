//! `/v0/observations`: one WebSocket, many named topics.
//!
//! State topics are latest-only: a subscriber gets the current value, then each change, with a
//! revision that is strictly increasing across the whole daemon. Equal bytes are not a change, so
//! nothing is sent. The epoch (`<daemonBootId>.<generation>`) lets a client resume: the same epoch
//! and revision answer `unchanged` instead of the value. Flow topics (offset ring of 256) are part
//! of the protocol; no flow topic is served by this daemon yet.

use crate::state::AppState;
use axum::extract::ws::{Message, Utf8Bytes, WebSocket};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::sync::{mpsc, watch};
use trail_api::ProtocolVersion;

const MAXIMUM_SUBSCRIPTIONS: usize = 64;
pub const MAXIMUM_CLIENT_MESSAGE_BYTES: usize = 1_048_576;
pub const MAXIMUM_SERVER_MESSAGE_BYTES: usize = 16 * 1_048_576;
const MAXIMUM_PARAMS: usize = 32;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Scope {
    Global,
    Device,
}

/// One registered topic.
#[derive(Clone, Copy, Debug)]
pub struct TopicDescriptor {
    pub name: &'static str,
    pub scope: Scope,
}

/// The state topics this daemon serves.
pub const TOPICS: &[TopicDescriptor] = &[
    TopicDescriptor { name: "devices", scope: Scope::Global },
    TopicDescriptor { name: "sessions", scope: Scope::Global },
];

#[derive(Clone, Debug)]
struct Reading {
    revision: u64,
    bytes: Arc<str>,
    observed_at: u64,
}

pub struct ObservationHub {
    boot_id: String,
    revision: AtomicU64,
    origin: Instant,
    topics: Mutex<HashMap<String, watch::Sender<Option<Reading>>>>,
    closing: watch::Sender<bool>,
}

impl ObservationHub {
    pub fn new(boot_id: String) -> Self {
        Self {
            boot_id,
            revision: AtomicU64::new(0),
            origin: Instant::now(),
            topics: Mutex::new(HashMap::new()),
            closing: watch::channel(false).0,
        }
    }

    fn epoch(&self) -> String {
        format!("{}.1", self.boot_id)
    }

    pub fn monotonic_nanoseconds(&self) -> u64 {
        self.origin.elapsed().as_nanos() as u64
    }

    fn sender(&self, key: &str) -> watch::Sender<Option<Reading>> {
        let mut topics = self.topics.lock().unwrap_or_else(|p| p.into_inner());
        topics.entry(key.to_string()).or_insert_with(|| watch::channel(None).0).clone()
    }

    /// Publishes a new value for a state topic; identical bytes publish nothing.
    pub fn publish(&self, topic: &str, device_id: Option<&str>, value: &impl serde::Serialize) {
        let bytes: Arc<str> = match serde_json::to_string(value) {
            Ok(text) => text.into(),
            Err(error) => {
                tracing::warn!(topic, %error, "observation value could not be encoded");
                return;
            }
        };
        let key = topic_key(topic, device_id);
        let sender = self.sender(&key);
        sender.send_if_modified(|current| {
            if current.as_ref().is_some_and(|r| r.bytes == bytes) {
                return false;
            }
            let revision = self.revision.fetch_add(1, Ordering::AcqRel) + 1;
            *current = Some(Reading { revision, bytes: bytes.clone(), observed_at: self.monotonic_nanoseconds() });
            true
        });
    }

    pub fn close_all(&self) {
        self.closing.send_replace(true);
    }
}

fn topic_key(topic: &str, device_id: Option<&str>) -> String {
    match device_id {
        Some(device) => format!("{topic}\u{0}{device}"),
        None => topic.to_string(),
    }
}

fn welcome(state: &AppState) -> Value {
    json!({
        "type": "observe.welcome",
        "version": { "major": ProtocolVersion::CURRENT.major, "minor": ProtocolVersion::CURRENT.minor },
        "daemonBootId": state.boot_id(),
        "topics": TOPICS.iter().map(|t| json!({
            "name": t.name,
            "class": "state",
            "scope": if t.scope == Scope::Global { "global" } else { "device" },
        })).collect::<Vec<_>>(),
        "limits": {
            "maximumSubscriptions": MAXIMUM_SUBSCRIPTIONS,
            "maximumMessageBytes": MAXIMUM_CLIENT_MESSAGE_BYTES,
            "maximumServerMessageBytes": MAXIMUM_SERVER_MESSAGE_BYTES,
        },
    })
}

fn protocol_error(field: &str, message: &str) -> Value {
    json!({
        "type": "observe.error",
        "error": {
            "code": "protocol_mismatch",
            "message": message,
            "retryable": false,
            "correlationId": crate::error::correlation_id(),
            "details": [{ "key": "field", "value": field }],
            "causes": [],
        }
    })
}

/// A subscription refused at subscribe time ends with `observe.unsubscribed` reason `error`. The
/// Swift daemon puts the subscription id in `correlationId` here; kept for parity.
fn subscribe_refusal(id: &str, field: &str, message: &str) -> Value {
    json!({
        "type": "observe.unsubscribed",
        "id": id,
        "reason": "error",
        "error": {
            "code": "invalid_argument",
            "message": message,
            "retryable": false,
            "correlationId": id,
            "details": [{ "key": "field", "value": field }],
            "causes": [],
        }
    })
}

fn request_refusal(id: &str, field: &str, message: &str) -> Value {
    json!({
        "type": "observe.error",
        "id": id,
        "error": {
            "code": "invalid_argument",
            "message": message,
            "retryable": false,
            "correlationId": crate::error::correlation_id(),
            "details": [{ "key": "field", "value": field }],
            "causes": [],
        }
    })
}

fn valid_identifier(value: &str) -> bool {
    !value.is_empty() && value.len() <= 64
}

/// Serves one observation connection until the client leaves or the daemon drains.
pub async fn serve(socket: WebSocket, state: AppState) {
    use futures_util::{SinkExt, StreamExt};
    let (mut sink, mut stream) = socket.split();
    let (out, mut outbox) = mpsc::channel::<Value>(256);
    let writer = tokio::spawn(async move {
        while let Some(message) = outbox.recv().await {
            let fatal = message.get("type").and_then(|t| t.as_str()) == Some("observe.error") && message.get("id").is_none();
            let text = message.to_string();
            if text.len() > MAXIMUM_SERVER_MESSAGE_BYTES {
                tracing::warn!(bytes = text.len(), "observation message over the server limit dropped");
                continue;
            }
            if sink.send(Message::Text(Utf8Bytes::from(text))).await.is_err() {
                break;
            }
            if fatal {
                break;
            }
        }
        if let Err(error) = sink.close().await {
            tracing::debug!(%error, "observation socket close after writer end");
        }
    });

    if out.send(welcome(&state)).await.is_err() {
        return;
    }
    let mut closing = state.observations().closing.subscribe();
    let mut hello_seen = false;
    let mut subscriptions: HashMap<String, tokio::task::JoinHandle<()>> = HashMap::new();

    loop {
        let message = tokio::select! {
            message = stream.next() => message,
            _ = closing.wait_for(|c| *c) => break,
        };
        let Some(Ok(message)) = message else { break };
        let text = match message {
            Message::Text(text) => text,
            Message::Binary(_) => {
                let _ = out.send(protocol_error("binary", "The observation request is invalid.")).await;
                break;
            }
            Message::Close(_) => break,
            Message::Ping(_) | Message::Pong(_) => continue,
        };
        if text.len() > MAXIMUM_CLIENT_MESSAGE_BYTES {
            let _ = out.send(protocol_error("frameSize", "The observation request is invalid.")).await;
            break;
        }
        let Ok(request) = serde_json::from_str::<Value>(&text) else {
            let _ = out.send(protocol_error("message", "The observation request is invalid.")).await;
            break;
        };
        let kind = request.get("type").and_then(|t| t.as_str()).unwrap_or("");
        if !hello_seen {
            if kind != "observe.hello" {
                let _ = out.send(protocol_error("hello", "The observation request is invalid.")).await;
                break;
            }
            if let Some(version) = request.get("version") {
                let same = version.get("major").and_then(|v| v.as_u64()) == Some(u64::from(ProtocolVersion::CURRENT.major))
                    && version.get("minor").and_then(|v| v.as_u64()) == Some(u64::from(ProtocolVersion::CURRENT.minor));
                if !same {
                    let _ = out.send(protocol_error("version", "The observation channel speaks another Trail protocol.")).await;
                    break;
                }
            }
            hello_seen = true;
            continue;
        }
        match kind {
            "observe.subscribe" => {
                let Some(id) = request.get("id").and_then(|v| v.as_str()).filter(|v| valid_identifier(v)) else {
                    let _ = out.send(protocol_error("id", "The observation request is invalid.")).await;
                    break;
                };
                subscriptions.retain(|_, task| !task.is_finished());
                if subscriptions.contains_key(id) {
                    let _ = out.send(request_refusal(id, "duplicateId", "The subscription id is already in use.")).await;
                    continue;
                }
                if subscriptions.len() >= MAXIMUM_SUBSCRIPTIONS {
                    let _ = out.send(subscribe_refusal(id, "subscriptionLimit", "The connection reached its subscription limit.")).await;
                    continue;
                }
                match open_subscription(&state, id, &request, out.clone()).await {
                    Ok(task) => {
                        subscriptions.insert(id.to_string(), task);
                    }
                    Err(refusal) => {
                        let _ = out.send(refusal).await;
                    }
                }
            }
            "observe.unsubscribe" => {
                let Some(id) = request.get("id").and_then(|v| v.as_str()).filter(|v| valid_identifier(v)) else {
                    let _ = out.send(protocol_error("id", "The observation request is invalid.")).await;
                    break;
                };
                match subscriptions.remove(id) {
                    Some(task) => {
                        task.abort();
                        let _ = out.send(json!({ "type": "observe.unsubscribed", "id": id, "reason": "client" })).await;
                    }
                    None => {
                        let _ = out.send(request_refusal(id, "id", "No live subscription has this id.")).await;
                    }
                }
            }
            "observe.ping" => {
                let Some(id) = request.get("id").and_then(|v| v.as_str()).filter(|v| valid_identifier(v)) else {
                    let _ = out.send(protocol_error("id", "The observation request is invalid.")).await;
                    break;
                };
                let _ = out.send(json!({ "type": "observe.pong", "id": id })).await;
            }
            _ => {
                let _ = out.send(protocol_error("type", "The observation request is invalid.")).await;
                break;
            }
        }
    }
    for (_, task) in subscriptions {
        task.abort();
    }
    drop(out);
    if let Err(error) = writer.await {
        tracing::debug!(%error, "observation writer ended abnormally");
    }
}

async fn open_subscription(
    state: &AppState,
    id: &str,
    request: &Value,
    out: mpsc::Sender<Value>,
) -> Result<tokio::task::JoinHandle<()>, Value> {
    let topic_name = request.get("topic").and_then(|t| t.as_str()).unwrap_or("");
    let Some(topic) = TOPICS.iter().find(|t| t.name == topic_name) else {
        return Err(subscribe_refusal(id, "topic", "The observation topic is unknown."));
    };
    let device = request.get("deviceId").and_then(|d| d.as_str());
    match (topic.scope, device) {
        (Scope::Global, Some(_)) => return Err(subscribe_refusal(id, "deviceId", "This topic does not take a device.")),
        (Scope::Device, None) => return Err(subscribe_refusal(id, "deviceId", "This topic needs a device.")),
        _ => {}
    }
    if let Some(params) = request.get("params") {
        let valid = params.as_object().is_some_and(|map| {
            map.len() <= MAXIMUM_PARAMS
                && map.iter().all(|(k, v)| !k.is_empty() && k.len() <= 256 && v.as_str().is_some_and(|s| s.len() <= 256))
        });
        if !valid {
            return Err(subscribe_refusal(id, "params", "The topic parameters are invalid."));
        }
    }
    let resume = request.get("resume");
    if let Some(resume) = resume {
        let epoch_ok = resume.get("epoch").and_then(|e| e.as_str()).is_some_and(|e| !e.is_empty() && e.len() <= 1024);
        if !epoch_ok {
            return Err(subscribe_refusal(id, "resume", "The resume cursor is invalid."));
        }
    }
    let hub = state.observations();
    let mut receiver = hub.sender(&topic_key(topic.name, device)).subscribe();
    let epoch = hub.epoch();
    let id = id.to_string();
    let resume_epoch = resume.and_then(|r| r.get("epoch")).and_then(|e| e.as_str()).map(str::to_string);
    let resume_revision = resume.and_then(|r| r.get("revision")).and_then(|r| r.as_u64());
    let topic_name = topic.name;
    Ok(tokio::spawn(async move {
        // The first value may not exist yet (the source has not produced one); wait for it.
        let first = match receiver.wait_for(Option::is_some).await {
            Ok(reading) => reading.clone().expect("waited for a value"),
            Err(_) => return,
        };
        let opening = if resume_epoch.as_deref() == Some(epoch.as_str()) && resume_revision == Some(first.revision) {
            json!({ "type": "observe.subscribed", "id": id, "topic": topic_name, "class": "state",
                    "epoch": epoch, "revision": first.revision, "unchanged": true })
        } else {
            let value: Value = serde_json::from_str(&first.bytes).unwrap_or(Value::Null);
            json!({ "type": "observe.subscribed", "id": id, "topic": topic_name, "class": "state",
                    "epoch": epoch, "revision": first.revision, "value": value })
        };
        if out.send(opening).await.is_err() {
            return;
        }
        receiver.mark_unchanged();
        while receiver.changed().await.is_ok() {
            let Some(reading) = receiver.borrow_and_update().clone() else { continue };
            let value: Value = serde_json::from_str(&reading.bytes).unwrap_or(Value::Null);
            let message = json!({ "type": "observe.state", "id": id, "revision": reading.revision,
                                  "observedAtMonotonicNanoseconds": reading.observed_at, "value": value });
            if out.send(message).await.is_err() {
                return;
            }
        }
    }))
}
