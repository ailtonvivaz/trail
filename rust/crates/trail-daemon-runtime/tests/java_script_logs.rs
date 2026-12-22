//! A React Native app's console beside the device's log.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use futures_util::FutureExt;
use serde_json::Value;
use tokio::sync::mpsc;
use trail_base::{DeviceId, TrailErrorCode};
use trail_daemon_runtime::{ConnectReactNative, DaemonJavaScriptLogs, LocateReactNative};
use trail_diagnostics::{
    LogBackfillRequest, LogBackfillResult, LogBackfillScope, LogEntry, LogFollowProviderEvent, LogSeverity, LogSource,
    LogSourceMerge,
};
use trail_react_native::{
    CdpConnection, CdpSession, CdpTransport, CdpTransportError, MetroEndpoint, MetroTarget, ReactNativeInspectionState,
    ReactNativeInspectorError, ReactNativeLocated, ReactNativeStatus, ReactNativeTargetCapabilities,
};

const APPLICATION: &str = "com.example.network";

/// A React Native target whose console holds `buffered` calls (replayed on `Runtime.enable`).
struct ConsoleTarget {
    buffered: Vec<&'static str>,
    frames: mpsc::UnboundedSender<Option<String>>,
    inbox: tokio::sync::Mutex<mpsc::UnboundedReceiver<Option<String>>>,
    closed: AtomicBool,
}

impl ConsoleTarget {
    fn new(buffered: &[&'static str]) -> Arc<Self> {
        let (frames, inbox) = mpsc::unbounded_channel();
        Arc::new(Self {
            buffered: buffered.to_vec(),
            frames,
            inbox: tokio::sync::Mutex::new(inbox),
            closed: AtomicBool::new(false),
        })
    }

    fn log(&self, message: &str, at: SystemTime) {
        let milliseconds = at.duration_since(UNIX_EPOCH).unwrap().as_secs_f64() * 1_000.0;
        let params = format!(
            r#"{{"type":"log","timestamp":{milliseconds},"args":[{{"type":"string","value":"{message}"}}]}}"#
        );
        self.push(format!(r#"{{"method":"Runtime.consoleAPICalled","params":{params}}}"#));
    }

    fn push(&self, frame: String) {
        self.frames.send(Some(frame)).unwrap();
    }

    fn end(&self) {
        self.closed.store(true, Ordering::SeqCst);
        // The reader may be gone already.
        let _ = self.frames.send(None);
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl CdpTransport for ConsoleTarget {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let object: Value = serde_json::from_str(&text).unwrap();
        if object["method"] == "Runtime.enable" {
            for message in &self.buffered {
                self.log(message, SystemTime::now());
            }
        }
        self.push(format!(r#"{{"id":{},"result":{{}}}}"#, object["id"]));
        Ok(())
    }

    async fn receive(&self) -> Result<String, CdpTransportError> {
        let frame = self.inbox.lock().await.recv().await.flatten();
        frame.ok_or_else(|| CdpTransportError::Failed("The network connection was lost.".into()))
    }

    async fn close(&self) {
        self.end();
    }
}

/// Hands out one prepared target per connect, in order; the last one again and again.
fn connecting(targets: &[Arc<ConsoleTarget>]) -> ConnectReactNative {
    let queue = Mutex::new(VecDeque::from(targets.to_vec()));
    Arc::new(move |_, _| {
        let mut queue = queue.lock().unwrap();
        let next = if queue.len() > 1 { queue.pop_front().unwrap() } else { queue[0].clone() };
        async move { Ok(Arc::new(CdpConnection::new(next)) as Arc<dyn CdpSession>) }.boxed()
    })
}

fn located(state: ReactNativeInspectionState) -> LocateReactNative {
    let connected = state == ReactNativeInspectionState::Connected;
    let target = MetroTarget {
        id: "4a97-1".into(),
        title: "com.example.network (Traffic iPhone)".into(),
        description: "React Native Bridgeless [C++ connection]".into(),
        app_id: Some(APPLICATION.into()),
        device_name: Some("Traffic iPhone".into()),
        logical_device_id: Some("4a97".into()),
        web_socket_debugger_url: "ws://127.0.0.1:8081/inspector/debug?device=4a97&page=1".into(),
        capabilities: ReactNativeTargetCapabilities { supports_multiple_debuggers: true, native_page_reloads: true },
    };
    let located = ReactNativeLocated {
        status: ReactNativeStatus { state, metro: connected.then(|| MetroEndpoint::new(8081)), target: None },
        target: connected.then_some(target),
    };
    Arc::new(move |_| {
        let located = located.clone();
        async move { Ok(located) }.boxed()
    })
}

fn request(source: Option<LogSource>) -> LogBackfillRequest {
    LogBackfillRequest::new(LogBackfillScope::Application, Some(APPLICATION.into()), 100, 30, source).unwrap()
}

fn system_backfill(request: &LogBackfillRequest, entries: Vec<LogEntry>) -> LogBackfillResult {
    LogBackfillResult {
        device_id: DeviceId::parse("ios-simulator:JS-LOGS").unwrap(),
        session_id: "session".into(),
        generation: 1,
        request: request.clone(),
        entries,
        truncated: false,
        dropped_line_count: 0,
        diagnostics: Vec::new(),
        coverage_start: None,
    }
}

fn messages(entries: &[LogEntry]) -> Vec<&str> {
    entries.iter().map(|entry| entry.message.as_str()).collect()
}

#[tokio::test]
async fn a_backfill_interleaves_the_apps_console_with_the_system_log_by_time() {
    let now = SystemTime::now();
    let ago = |seconds| now - Duration::from_secs(seconds);
    let target = ConsoleTarget::new(&[]);
    // Buffered calls one and three seconds ago; the system entry sits between them.
    target.log("stale", ago(120));
    target.log("older js", ago(3));
    target.log("newer js", ago(1));
    let logs = DaemonJavaScriptLogs::new(connecting(&[target]));
    let request = request(None);
    let mut system = LogEntry::new("system", LogSeverity::Info, "system");
    system.source_timestamp = Some(LogSourceMerge::timestamp(ago(2)));

    let connected = located(ReactNativeInspectionState::Connected);
    let result = logs.backfill(&request, system_backfill(&request, vec![system]), &connected, now).await.unwrap();
    assert_eq!(messages(&result.entries), ["older js", "system", "newer js"]);
    let sources: Vec<_> = result.entries.iter().map(|entry| entry.source).collect();
    assert_eq!(sources, [LogSource::Javascript, LogSource::System, LogSource::Javascript]);
}

#[tokio::test]
async fn without_metro_the_system_log_stands_and_a_javascript_read_says_why_there_is_none() {
    let logs = DaemonJavaScriptLogs::new(Arc::new(|_, _| panic!("nothing to connect to")));
    let (no_metro, now) = (located(ReactNativeInspectionState::NoMetro), SystemTime::now());
    let both = request(None);
    let system = LogEntry::new("s", LogSeverity::Info, "s");
    let result =
        logs.backfill(&both, system_backfill(&both, vec![system.clone()]), &no_metro, now).await.unwrap();
    assert_eq!(result.entries, [system]);

    let javascript = request(Some(LogSource::Javascript));
    let refused =
        logs.backfill(&javascript, system_backfill(&javascript, Vec::new()), &no_metro, now).await.unwrap_err();
    let ReactNativeInspectorError::Trail(error) = refused else { panic!("not a Trail error: {refused}") };
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reactNativeState"), Some("noMetro"));

    assert!(LogBackfillRequest::new(LogBackfillScope::Device, None, 100, 30, Some(LogSource::Javascript)).is_err());
}

#[tokio::test]
async fn a_follow_skips_the_replay_and_reattaches_after_a_relaunch_with_the_new_processs_logs() {
    let first = ConsoleTarget::new(&["already seen"]);
    let second = ConsoleTarget::new(&["new process started"]);
    let logs = DaemonJavaScriptLogs::new(connecting(&[first.clone(), second.clone()]))
        .with_reattach_delay(Duration::from_millis(1));
    let mut follow = logs.follow(APPLICATION, located(ReactNativeInspectionState::Connected)).await.unwrap();
    first.log("live", SystemTime::now());
    first.end();

    let mut heard = Vec::new();
    while heard.len() < 2 {
        let next = tokio::time::timeout(Duration::from_secs(5), follow.events.next()).await.unwrap();
        if let LogFollowProviderEvent::Entry(entry) = next.unwrap().unwrap() {
            heard.push(entry.message);
        }
    }
    assert_eq!(heard, ["live", "new process started"]);
    follow.close().await;
    assert!(second.is_closed());
}
