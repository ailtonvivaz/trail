use async_trait::async_trait;
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::{Mutex, mpsc};
use trail_diagnostics::{
    JavaScriptLogDetail, JavaScriptStackFrame, LogEntry, LogFollowProviderEvent, LogSeverity, LogSource,
    LogSourceMerge,
};
use trail_react_native::{
    CdpConnection, CdpTransport, CdpTransportError, MetroEndpoint, MetroHttpError, MetroHttpPosting,
    MetroSymbolicator, ReactNativeConsoleMapper, ReactNativeConsoleReader,
};

/// Payloads as RN 0.86 on iOS sent them (sample app, Hermes).
const AGENT_NOTICE: &str = r#"{"type":"info","timestamp":1793469871860.769,"context":"main#InstanceAgent","args":[{"type":"string","value":"NOTE: You are using an unsupported debugging client."}],"executionContextId":1}"#;

const BEFORE: &str = r#"{"args":[{"type":"string","value":"trail-probe-before"},{"className":"Object","description":"Object","objectId":"1","type":"object"}],"executionContextId":1,"stackTrace":{"callFrames":[{"columnNumber":11,"functionName":"global","lineNumber":0,"scriptId":"6","url":""}]},"timestamp":1793469871242.553,"type":"log"}"#;

const OBJECTS: &str = r#"{"args":[{"type":"string","value":"obj"},{"className":"Object","description":"Object","objectId":"6","preview":{"description":"Object","overflow":false,"properties":[{"name":"a","type":"object","value":"Object"},{"name":"s","type":"string","value":"x"}],"type":"object"},"type":"object"},{"className":"Array","description":"Array(2)","objectId":"7","preview":{"description":"Array(2)","overflow":false,"properties":[{"name":"0","type":"number","value":"3"},{"name":"1","type":"number","value":"4"}],"subtype":"array","type":"object"},"subtype":"array","type":"object"},{"subtype":"null","type":"object","value":null},{"type":"undefined"},{"type":"boolean","value":true},{"type":"number","value":1.5},{"type":"number","value":42}],"executionContextId":1,"stackTrace":{"callFrames":[{"columnNumber":39,"functionName":"anonymous","lineNumber":1168,"scriptId":"8","url":"http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true"}]},"timestamp":1793470019866.472,"type":"log"}"#;

const UNCAUGHT: &str = r#"{"args":[{"className":"Error","description":"TypeError: Cannot read property 'x' of null\n    at anonymous (:1:21)","objectId":"8","subtype":"error","type":"object"}],"executionContextId":1,"timestamp":1793470019900.0,"type":"error"}"#;

const THROWN: &str = r#"{"timestamp":1793470019950.0,"exceptionDetails":{"exceptionId":1,"text":"Uncaught","lineNumber":0,"columnNumber":0,"exception":{"type":"object","subtype":"error","className":"Error","description":"Error: boom\n    at f (app.js:3:9)"},"stackTrace":{"callFrames":[{"functionName":"f","url":"app.js","lineNumber":2,"columnNumber":8,"scriptId":"1"}]}}}"#;

const PREVIEWED: &str = r#"trail-probe-before {id: "failure", count: 2, nested: Object}"#;

#[test]
fn a_console_call_keeps_its_level_arguments_and_stack() {
    let entry = ReactNativeConsoleMapper::console_call(OBJECTS).unwrap().unwrap();
    assert_eq!(entry.source, LogSource::Javascript);
    assert_eq!(entry.severity, LogSeverity::Info);
    assert_eq!(entry.source_level.as_deref(), Some("log"));
    assert_eq!(entry.message, r#"obj {a: Object, s: "x"} [3, 4] null undefined true 1.5 42"#);
    assert!(entry.source_timestamp.as_deref().unwrap().starts_with("2026-10-31 "));
    assert!(LogSourceMerge::date(entry.source_timestamp.as_deref()).is_some());
    let detail = entry.javascript.unwrap();
    let frame = &detail.stack[0];
    assert_eq!(
        frame.url.as_deref(),
        Some("http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true")
    );
    assert_eq!((frame.line, frame.column), (Some(1169), Some(40)));
    assert!(!detail.is_exception);
}

#[test]
fn the_inspectors_own_notice_is_not_the_apps_log() {
    assert!(ReactNativeConsoleMapper::console_call(AGENT_NOTICE).unwrap().is_none());
}

#[test]
fn an_uncaught_error_reads_as_its_message_and_stack() {
    let entry = ReactNativeConsoleMapper::console_call(UNCAUGHT).unwrap().unwrap();
    assert_eq!(entry.severity, LogSeverity::Error);
    assert!(entry.message.starts_with("TypeError: Cannot read property 'x' of null"));
}

#[test]
fn a_thrown_exception_is_an_error_entry_marked_as_an_exception() {
    let entry = ReactNativeConsoleMapper::exception(THROWN).unwrap();
    assert_eq!(entry.severity, LogSeverity::Error);
    assert!(entry.message.starts_with("Error: boom"));
    let detail = entry.javascript.unwrap();
    assert!(detail.is_exception);
    assert_eq!(
        detail.stack.first(),
        Some(&JavaScriptStackFrame::new(Some("f".into()), Some("app.js".into()), Some(3), Some(9), false))
    );
}

/// A target that replays `replay` as console events before answering `Runtime.enable`.
struct ReplayingSocket {
    replay: Vec<&'static str>,
    sender: mpsc::UnboundedSender<Option<String>>,
    inbox: Mutex<mpsc::UnboundedReceiver<Option<String>>>,
    closed: AtomicBool,
}

impl ReplayingSocket {
    fn new(replay: &[&'static str]) -> Arc<Self> {
        let (sender, inbox) = mpsc::unbounded_channel();
        Arc::new(Self { replay: replay.to_vec(), sender, inbox: Mutex::new(inbox), closed: AtomicBool::new(false) })
    }

    fn push(&self, frame: String) {
        self.sender.send(Some(frame)).unwrap();
    }

    fn emit(&self, event: &str, params: &str) {
        self.push(format!(r#"{{"method":"{event}","params":{params}}}"#));
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl CdpTransport for ReplayingSocket {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let object: Value = serde_json::from_str(&text).unwrap();
        let id = object["id"].as_i64().unwrap();
        let method = object["method"].as_str().unwrap();
        if method == "Runtime.enable" {
            for params in &self.replay {
                self.emit("Runtime.consoleAPICalled", params);
            }
        }
        if method == "Runtime.getProperties" {
            let properties = json!([
                { "name": "id", "enumerable": true, "value": { "type": "string", "value": "failure" } },
                { "name": "count", "enumerable": true, "value": { "type": "number", "value": 2 } },
                { "name": "nested", "enumerable": true, "value":
                    { "type": "object", "className": "Object", "description": "Object", "objectId": "9" } },
            ]);
            self.push(json!({ "id": id, "result": { "result": properties } }).to_string());
            return Ok(());
        }
        self.push(format!(r#"{{"id":{id},"result":{{}}}}"#));
        Ok(())
    }

    async fn receive(&self) -> Result<String, CdpTransportError> {
        let lost = || CdpTransportError::Failed("the connection was lost".into());
        if self.is_closed() {
            return Err(lost());
        }
        self.inbox.lock().await.recv().await.flatten().ok_or_else(lost)
    }

    async fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        // The receiver may be gone already.
        let _ = self.sender.send(None);
    }
}

fn connection(socket: &Arc<ReplayingSocket>) -> Arc<CdpConnection> {
    Arc::new(CdpConnection::new(socket.clone()))
}

fn messages(entries: &[LogEntry]) -> Vec<&str> {
    entries.iter().map(|entry| entry.message.as_str()).collect()
}

#[tokio::test]
async fn a_replayed_object_without_preview_is_shown_from_its_own_properties() {
    let socket = ReplayingSocket::new(&[BEFORE]);
    let entries = ReactNativeConsoleReader::backfill(connection(&socket), 10).await.unwrap();
    assert_eq!(messages(&entries), [PREVIEWED]);
}

#[tokio::test]
async fn backfill_is_the_replay_and_follow_skips_it() {
    let replay = [AGENT_NOTICE, BEFORE, UNCAUGHT];
    let backfill_socket = ReplayingSocket::new(&replay);
    let entries = ReactNativeConsoleReader::backfill(connection(&backfill_socket), 10).await.unwrap();
    assert_eq!(
        messages(&entries),
        [PREVIEWED, "TypeError: Cannot read property 'x' of null\n    at anonymous (:1:21)"]
    );
    assert!(backfill_socket.is_closed());

    let limited = ReactNativeConsoleReader::backfill(connection(&ReplayingSocket::new(&replay)), 1).await.unwrap();
    assert_eq!(limited.len(), 1);

    let follow_socket = ReplayingSocket::new(&replay);
    let mut subscription = ReactNativeConsoleReader::follow(connection(&follow_socket), false).await.unwrap();
    follow_socket.emit("Runtime.consoleAPICalled", OBJECTS);
    follow_socket.emit("Runtime.exceptionThrown", THROWN);
    let mut followed = Vec::new();
    while followed.len() < 2 {
        if let LogFollowProviderEvent::Entry(entry) = subscription.events.next().await.unwrap().unwrap() {
            followed.push(entry.message);
        }
    }
    assert!(followed[0].starts_with("obj "));
    assert!(followed[1].starts_with("Error: boom"));
    subscription.close().await;
    assert!(follow_socket.is_closed());
}

const BUNDLE: &str = "http://127.0.0.1:8081/node_modules/expo-router/entry.bundle//&platform=ios&dev=true";

fn entry(frames: &[(i64, i64)]) -> LogEntry {
    let stack = frames
        .iter()
        .map(|(line, column)| {
            JavaScriptStackFrame::new(Some("f".into()), Some(BUNDLE.into()), Some(*line), Some(*column), false)
        })
        .collect();
    let mut entry = LogEntry::new("{}", LogSeverity::Info, "m");
    entry.source = LogSource::Javascript;
    entry.javascript = Some(JavaScriptLogDetail::new(Some("log".into()), false, stack));
    entry
}

#[derive(Default)]
struct SymbolicatingMetro {
    calls: AtomicUsize,
}

#[async_trait]
impl MetroHttpPosting for SymbolicatingMetro {
    async fn post(&self, url: &str, body: Vec<u8>) -> Result<(Vec<u8>, u16), MetroHttpError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        assert_eq!(url, "http://127.0.0.1:8081/symbolicate");
        let request: Value = serde_json::from_slice(&body).unwrap();
        let answer: Vec<Value> = request["stack"]
            .as_array()
            .unwrap()
            .iter()
            .map(|frame| {
                if frame["lineNumber"] == 1169 {
                    json!({ "file": "/repo/node_modules/@react-native/js-polyfills/console.js",
                        "lineNumber": 667, "column": 38, "methodName": "log", "collapse": true })
                } else {
                    json!({ "file": "/repo/src/screens/Network.tsx",
                        "lineNumber": 42, "column": 7, "methodName": "fire", "collapse": false })
                }
            })
            .collect();
        Ok((json!({ "stack": answer }).to_string().into_bytes(), 200))
    }
}

#[tokio::test]
async fn distinct_frames_go_to_metro_in_one_request() {
    let metro = Arc::new(SymbolicatingMetro::default());
    let symbolicator = MetroSymbolicator::with_http(MetroEndpoint::new(8081), metro.clone());
    let resolved = symbolicator.symbolicate(vec![entry(&[(1169, 40), (56887, 34)]), entry(&[(1169, 40)])]).await;
    assert_eq!(metro.calls.load(Ordering::SeqCst), 1);
    let first = resolved[0].javascript.as_ref().unwrap();
    let origin = first.origin().unwrap();
    assert_eq!(origin.url.as_deref(), Some("/repo/src/screens/Network.tsx"));
    assert_eq!(origin.line, Some(42));
    assert!(first.stack[0].is_internal);
    assert_eq!(
        resolved[1].javascript.as_ref().unwrap().stack[0].url.as_deref(),
        Some("/repo/node_modules/@react-native/js-polyfills/console.js")
    );
}

struct NoMetro;

#[async_trait]
impl MetroHttpPosting for NoMetro {
    async fn post(&self, _: &str, _: Vec<u8>) -> Result<(Vec<u8>, u16), MetroHttpError> {
        Err(MetroHttpError("cannot connect to host".into()))
    }
}

#[tokio::test]
async fn without_metro_the_frames_keep_the_bundle_path_without_its_query() {
    let symbolicator = MetroSymbolicator::with_http(MetroEndpoint::new(8081), Arc::new(NoMetro));
    let resolved = symbolicator.symbolicate(vec![entry(&[(1169, 40)])]).await;
    let frame = &resolved[0].javascript.as_ref().unwrap().stack[0];
    assert_eq!(frame.url.as_deref(), Some("/node_modules/expo-router/entry.bundle"));
    assert_eq!(frame.line, Some(1169));
}
