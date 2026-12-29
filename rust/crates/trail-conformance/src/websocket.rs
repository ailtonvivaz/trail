//! The observation channel, message by message.

use crate::Outcome;
use crate::compare::{differences, normalized};
use crate::endpoint::Endpoint;
use crate::http::PROTOCOL_VERSION;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::{Error, Message};

/// How long silence lasts before the channel is taken to have nothing more to say.
const QUIET: Duration = Duration::from_millis(400);

fn hello() -> Value {
    json!({"type": "observe.hello", "version": {"major": 0, "minor": 10}, "client": {"kind": "test", "instanceId": "conformance"}})
}

/// Each script is what one connection sends after the welcome.
fn scripts() -> Vec<(&'static str, Vec<Message>)> {
    let text = |value: Value| Message::text(value.to_string());
    let after_hello = |values: Vec<Value>| std::iter::once(hello()).chain(values).map(text).collect::<Vec<_>>();
    let long = "x".repeat(65);
    vec![
        ("silence", vec![]),
        ("a hello", after_hello(vec![])),
        ("a hello without a version", vec![text(json!({"type": "observe.hello"}))]),
        (
            "a hello of another version",
            vec![text(json!({"type": "observe.hello", "version": {"major": 9, "minor": 0}}))],
        ),
        ("a second hello", after_hello(vec![hello()])),
        ("no hello first", vec![text(json!({"type": "observe.ping", "id": "1"}))]),
        ("text that is not JSON", vec![Message::text("nonsense")]),
        ("an array", vec![Message::text("[]")]),
        ("a binary message", vec![Message::binary(vec![1, 2, 3])]),
        ("an unknown type", after_hello(vec![json!({"type": "observe.nonsense", "id": "1"})])),
        ("no type", after_hello(vec![json!({"id": "1"})])),
        ("a ping", after_hello(vec![json!({"type": "observe.ping", "id": "1"})])),
        ("a ping without an id", after_hello(vec![json!({"type": "observe.ping"})])),
        ("an id that is too long", after_hello(vec![json!({"type": "observe.ping", "id": long})])),
        ("an unknown field", after_hello(vec![json!({"type": "observe.ping", "id": "1", "surprise": true})])),
        ("an unknown topic", after_hello(vec![json!({"type": "observe.subscribe", "id": "1", "topic": "nonsense"})])),
        ("no topic", after_hello(vec![json!({"type": "observe.subscribe", "id": "1"})])),
        (
            "a device on a global topic",
            after_hello(vec![json!({"type": "observe.subscribe", "id": "1", "topic": "sessions", "deviceId": "x"})]),
        ),
        (
            "no device on a device topic",
            after_hello(vec![json!({"type": "observe.subscribe", "id": "1", "topic": "rotationLock"})]),
        ),
        (
            "a device nobody has",
            after_hello(vec![
                json!({"type": "observe.subscribe", "id": "1", "topic": "rotationLock", "deviceId": "no such device"}),
            ]),
        ),
        (
            "an unknown parameter",
            after_hello(vec![
                json!({"type": "observe.subscribe", "id": "1", "topic": "sessions", "params": {"nonsense": "1"}}),
            ]),
        ),
        (
            "a resume without an epoch",
            after_hello(vec![
                json!({"type": "observe.subscribe", "id": "1", "topic": "sessions", "resume": {"revision": 1}}),
            ]),
        ),
        (
            "a resume of another epoch",
            after_hello(vec![
                json!({"type": "observe.subscribe", "id": "1", "topic": "sessions", "resume": {"epoch": "other.1", "revision": 1}}),
            ]),
        ),
        ("the sessions topic", after_hello(vec![json!({"type": "observe.subscribe", "id": "1", "topic": "sessions"})])),
        (
            "the quit settings topic",
            after_hello(vec![json!({"type": "observe.subscribe", "id": "1", "topic": "quitSettings"})]),
        ),
        (
            "the same id twice, then its end",
            after_hello(vec![
                json!({"type": "observe.subscribe", "id": "1", "topic": "sessions"}),
                json!({"type": "observe.subscribe", "id": "1", "topic": "sessions"}),
                json!({"type": "observe.unsubscribe", "id": "1"}),
                json!({"type": "observe.unsubscribe", "id": "1"}),
            ]),
        ),
        (
            "more subscriptions than the limit",
            after_hello(
                (0..65)
                    .map(|id| json!({"type": "observe.subscribe", "id": id.to_string(), "topic": "sessions"}))
                    .collect(),
            ),
        ),
    ]
}

/// Runs every script whose name contains `filter` against both daemons.
pub async fn compare(reference: &Endpoint, candidate: &Endpoint, filter: &str) -> Vec<Outcome> {
    let scripted = scripts()
        .into_iter()
        .map(|(name, script)| (format!("observations: {name}"), script))
        .filter(|(case, _)| case.contains(filter))
        .map(|(case, script)| async move {
            let (left, right) = tokio::join!(transcript(reference, &script), transcript(candidate, &script));
            Outcome { case, differences: differences(&left, &right), took: Duration::ZERO }
        });
    let mut outcomes: Vec<Outcome> = futures_util::stream::iter(scripted).buffered(8).collect().await;
    for (name, protocol, authorized) in [
        ("without a token", PROTOCOL_VERSION, false),
        ("of another version", "9.9", true),
        ("without a version", "", true),
    ] {
        let case = format!("upgrade: {name}");
        if case.contains(filter) {
            let (left, right) =
                tokio::join!(refusal(reference, protocol, authorized), refusal(candidate, protocol, authorized));
            outcomes.push(Outcome { case, differences: differences(&left, &right), took: Duration::ZERO });
        }
    }
    outcomes
}

/// Everything the daemon says to `script`, in order, and how the channel ended. Messages of
/// different subscriptions may interleave, so answers are grouped by their id.
async fn transcript(endpoint: &Endpoint, script: &[Message]) -> Value {
    let request = match upgrade(endpoint, PROTOCOL_VERSION, true) {
        Ok(request) => request,
        Err(error) => return json!({ "error": error }),
    };
    let (mut socket, response) = match tokio_tungstenite::connect_async(request).await {
        Ok(connected) => connected,
        Err(error) => return json!({ "error": error.to_string() }),
    };
    let protocol =
        response.headers().get("x-trail-protocol-version").and_then(|value| value.to_str().ok()).map(str::to_owned);
    for message in script {
        if socket.send(message.clone()).await.is_err() {
            break;
        }
    }
    let mut messages: Vec<Value> = Vec::new();
    let mut end = "open";
    loop {
        match tokio::time::timeout(QUIET, socket.next()).await {
            Err(_) => break,
            Ok(None | Some(Err(_))) => {
                end = "closed";
                break;
            }
            Ok(Some(Ok(Message::Close(frame)))) => {
                messages.push(json!({ "close": frame.map(|frame| (u16::from(frame.code), frame.reason.to_string())) }));
                end = "closed";
                break;
            }
            Ok(Some(Ok(Message::Text(text)))) => {
                messages.push(normalized(&serde_json::from_str(&text).unwrap_or(json!(text.as_str()))))
            }
            Ok(Some(Ok(_))) => {}
        }
    }
    messages.sort_by_key(|message| {
        message["id"].as_str().map(|id| (1, id.parse::<u32>().unwrap_or(u32::MAX))).unwrap_or((0, 0))
    });
    json!({ "protocol": protocol, "messages": messages, "end": end })
}

async fn refusal(endpoint: &Endpoint, protocol: &str, authorized: bool) -> Value {
    let request = match upgrade(endpoint, protocol, authorized) {
        Ok(request) => request,
        Err(error) => return json!({ "error": error }),
    };
    match tokio_tungstenite::connect_async(request).await {
        Ok(_) => json!("upgraded"),
        Err(Error::Http(response)) => json!({
            "status": response.status().as_u16(),
            "body": response.body().as_ref().map(|body| String::from_utf8_lossy(body).into_owned()),
        }),
        Err(error) => json!({ "error": error.to_string() }),
    }
}

fn upgrade(
    endpoint: &Endpoint,
    protocol: &str,
    authorized: bool,
) -> Result<tokio_tungstenite::tungstenite::handshake::client::Request, String> {
    let mut request =
        format!("ws://{}/v0/observations", endpoint.host()).into_client_request().map_err(|error| error.to_string())?;
    let mut insert = |name: &'static str, value: String| -> Result<(), String> {
        request.headers_mut().insert(name, value.parse().map_err(|_| format!("{name} is not a header value"))?);
        Ok(())
    };
    if authorized {
        insert("authorization", format!("Bearer {}", endpoint.token))?;
    }
    if !protocol.is_empty() {
        insert("x-trail-protocol-version", protocol.into())?;
    }
    Ok(request)
}
