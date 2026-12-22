use crate::cdp_connection::{CDP_EVENT_BUFFER, CdpError, CdpEvent, CdpSession};
use crate::log::LOG;
use crate::react_native_console_mapper::ReactNativeConsoleMapper;
use serde_json::{Map, Value, json};
use std::sync::{Arc, Mutex};
use trail_base::{Buffering, OwnedTask, event_stream};
use trail_diagnostics::{
    LogEntry, LogFollowLimits, LogFollowProviderEvent, LogFollowProviderSubscription,
};
use trail_logging::LogValue;

/// Reads a React Native app's console through its inspector.
///
/// Enabling the Runtime domain makes the target replay the console messages it buffered since
/// the app started, before answering. So one short session is a backfill, and a long session
/// that skips the replay is a follow. Both own the connection they are given and close it.
pub struct ReactNativeConsoleReader;

const MAXIMUM_PREVIEWED_OBJECTS: usize = 8;
const MAXIMUM_PREVIEW_PROPERTIES: usize = 32;

impl ReactNativeConsoleReader {
    /// The buffered console, oldest first, at most the last `limit` entries.
    pub async fn backfill(
        connection: Arc<dyn CdpSession>,
        limit: usize,
    ) -> Result<Vec<LogEntry>, CdpError> {
        connection.start().await;
        let mut stream = connection.subscribe(CDP_EVENT_BUFFER).await;
        let replayed = match connection.call_marking_events("Runtime.enable", json!({})).await {
            Ok((_, replayed)) => replayed,
            Err(error) => {
                connection.close().await;
                return Err(error);
            }
        };
        let mut entries = Vec::new();
        if replayed > 0 {
            let mut events = Vec::new();
            while let Some(event) = stream.next().await {
                let last = event.sequence >= replayed;
                events.push(event);
                if last {
                    break;
                }
            }
            for event in &events[events.len().saturating_sub(limit.saturating_mul(2))..] {
                if let Some(entry) = entry_previewing(event, connection.as_ref()).await {
                    entries.push(entry);
                }
            }
        }
        connection.close().await;
        entries.drain(..entries.len().saturating_sub(limit));
        Ok(entries)
    }

    /// Console calls and uncaught exceptions from now on. The stream ends when the session does
    /// (app killed, Metro gone) and closing the subscription closes the session. A session opened
    /// on a relaunched app passes `include_replay`: its buffer is all news to the follower.
    pub async fn follow(
        connection: Arc<dyn CdpSession>,
        include_replay: bool,
    ) -> Result<LogFollowProviderSubscription, CdpError> {
        connection.start().await;
        let mut events = connection.subscribe(CDP_EVENT_BUFFER).await;
        let replayed = match connection.call_marking_events("Runtime.enable", json!({})).await {
            Ok((_, replayed)) if include_replay => replayed.min(0),
            Ok((_, replayed)) => replayed,
            Err(error) => {
                connection.close().await;
                return Err(error);
            }
        };
        let (sender, stream) = event_stream(Buffering::Newest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
        let reader = connection.clone();
        let output = sender.clone();
        let pump = OwnedTask::spawn(async move {
            while let Some(event) = events.next().await {
                if event.sequence <= replayed {
                    continue;
                }
                if let Some(entry) = entry_previewing(&event, reader.as_ref()).await {
                    output.send(Ok(LogFollowProviderEvent::Entry(entry)));
                }
            }
            output.finish();
        });
        let cancel = pump.abort_handle();
        sender.on_termination(move |_| cancel.abort());
        let pump = Arc::new(Mutex::new(Some(pump)));
        Ok(LogFollowProviderSubscription::new(stream, move || {
            let (pump, connection, sender) = (pump.clone(), connection.clone(), sender.clone());
            async move {
                // Dropping the task cancels it.
                let task = pump.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
                drop(task);
                connection.close().await;
                sender.finish();
            }
        }))
    }
}

/// Replayed console calls carry objects without a `preview`. Their own properties are read
/// with `Runtime.getProperties`, an inspector read that runs no app code (unlike calling a
/// function on the object), and written in as the preview the live event would have had.
async fn entry_previewing(event: &CdpEvent, connection: &dyn CdpSession) -> Option<LogEntry> {
    let unpreviewed = |arg: &Value| arg.get("objectId").is_some() && arg.get("preview").is_none();
    if event.method != "Runtime.consoleAPICalled" {
        return entry(event);
    }
    let mut params = match serde_json::from_str::<Value>(&event.params) {
        Ok(params) => params,
        Err(_) => return entry(event),
    };
    let Some(args) = params.get_mut("args").and_then(Value::as_array_mut) else { return entry(event) };
    if !args.iter().all(Value::is_object) || !args.iter().any(unpreviewed) {
        return entry(event);
    }
    let mut previewed = 0;
    for arg in args.iter_mut() {
        if previewed >= MAXIMUM_PREVIEWED_OBJECTS {
            break;
        }
        if arg.get("preview").is_some() || arg.get("subtype").and_then(Value::as_str) == Some("error") {
            continue;
        }
        let Some(object_id) = arg.get("objectId").and_then(Value::as_str).map(str::to_owned) else { continue };
        previewed += 1;
        if let Some(object) = arg.as_object_mut()
            && let Some(preview) = preview(&object_id, object, connection).await
        {
            object.insert("preview".into(), preview);
        }
    }
    entry(&CdpEvent { method: event.method.clone(), params: params.to_string().into(), sequence: event.sequence })
}

async fn preview(object_id: &str, object: &Map<String, Value>, connection: &dyn CdpSession) -> Option<Value> {
    let params = json!({ "objectId": object_id, "ownProperties": true, "generatePreview": false });
    let result = match connection.call("Runtime.getProperties", params).await {
        Ok(result) => result,
        Err(error) => {
            LOG.debug("A replayed console object could not be previewed", &[("cause", LogValue::private(&error))]);
            return None;
        }
    };
    let properties: Vec<&Value> = result
        .get("result")
        .and_then(Value::as_array)
        .map(|properties| {
            properties.iter().filter(|property| property.get("enumerable") != Some(&Value::Bool(false))).collect()
        })
        .unwrap_or_default();
    let shown: Vec<Value> = properties
        .iter()
        .take(MAXIMUM_PREVIEW_PROPERTIES)
        .filter_map(|property| {
            let name = property.get("name")?.as_str()?;
            let value = property.get("value")?.as_object()?;
            let mut item = Map::new();
            item.insert("name".into(), name.into());
            item.insert("type".into(), value.get("type").and_then(Value::as_str).unwrap_or("object").into());
            if let Some(subtype) = value.get("subtype") {
                item.insert("subtype".into(), subtype.clone());
            }
            match value.get("value").filter(|literal| !literal.is_null()) {
                Some(literal) => {
                    item.insert("value".into(), literal_text(literal).into());
                }
                None => {
                    if let Some(description) = value.get("description") {
                        item.insert("value".into(), description.clone());
                    }
                }
            }
            Some(Value::Object(item))
        })
        .collect();
    let mut preview = Map::new();
    preview.insert("type".into(), object.get("type").cloned().unwrap_or_else(|| "object".into()));
    preview.insert("overflow".into(), (properties.len() > shown.len()).into());
    preview.insert("properties".into(), shown.into());
    for key in ["subtype", "description"] {
        if let Some(value) = object.get(key) {
            preview.insert(key.into(), value.clone());
        }
    }
    Some(Value::Object(preview))
}

/// A property's literal as a preview spells it; booleans read `1` and `0`.
fn literal_text(literal: &Value) -> String {
    match literal {
        Value::String(text) => text.clone(),
        Value::Bool(flag) => i32::from(*flag).to_string(),
        other => other.to_string(),
    }
}

fn entry(event: &CdpEvent) -> Option<LogEntry> {
    let read = match event.method.as_str() {
        "Runtime.consoleAPICalled" => ReactNativeConsoleMapper::console_call(&event.params),
        "Runtime.exceptionThrown" => ReactNativeConsoleMapper::exception(&event.params).map(Some),
        _ => return None,
    };
    match read {
        Ok(entry) => entry,
        Err(error) => {
            LOG.debug(
                "Dropped a JavaScript console event that could not be read",
                &[("method", LogValue::private(&event.method)), ("cause", LogValue::private(&error))],
            );
            None
        }
    }
}
