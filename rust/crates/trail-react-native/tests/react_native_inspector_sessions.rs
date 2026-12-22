use async_trait::async_trait;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_react_native::{
    CdpConnection, CdpError, CdpSession, CdpTransport, CdpTransportClosed, CdpTransportError, MetroEndpoint,
    MetroTarget, ReactNativeInspectorError, ReactNativeInspectorSessions, ReactNativeTargetCapabilities,
};

type Frame = Result<String, CdpTransportError>;

/// A target socket: replays `replay` console calls on `Runtime.enable`, answers everything else,
/// and can close like React Native does when another debugger opens.
struct TargetSocket {
    replay: Vec<&'static str>,
    sender: mpsc::UnboundedSender<Frame>,
    inbox: tokio::sync::Mutex<mpsc::UnboundedReceiver<Frame>>,
    methods: Mutex<Vec<String>>,
}

impl TargetSocket {
    fn new(replay: Vec<&'static str>) -> Self {
        let (sender, inbox) = mpsc::unbounded_channel();
        Self { replay, sender, inbox: tokio::sync::Mutex::new(inbox), methods: Mutex::default() }
    }

    fn push(&self, frame: Frame) {
        // The socket may be gone already.
        let _ = self.sender.send(frame);
    }

    fn console(&self, value: &str) {
        let params = json!({ "type": "log", "timestamp": 1_793_470_019_866.0_f64,
            "args": [{ "type": "string", "value": value }] });
        self.push(Ok(json!({ "method": "Runtime.consoleAPICalled", "params": params }).to_string()));
    }

    fn network(&self) {
        self.push(Ok(r#"{"method":"Network.requestWillBeSent","params":{}}"#.into()));
    }

    fn end(&self) {
        self.push(Err(CdpTransportError::Failed("the connection was lost".into())));
    }

    fn end_with_new_debugger(&self) {
        let closed = CdpTransportClosed { code: 1000, reason: NEW_DEBUGGER.into() };
        self.push(Err(CdpTransportError::Closed(closed)));
    }
}

#[async_trait]
impl CdpTransport for TargetSocket {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let object: Value = serde_json::from_str(&text).unwrap();
        let method = object["method"].as_str().unwrap().to_owned();
        self.methods.lock().unwrap().push(method.clone());
        if method == "Runtime.enable" {
            for value in &self.replay {
                self.console(value);
            }
        }
        self.push(Ok(format!(r#"{{"id":{},"result":{{}}}}"#, object["id"])));
        Ok(())
    }

    async fn receive(&self) -> Frame {
        self.inbox.lock().await.recv().await.unwrap_or(Err(CdpTransportError::Failed("closed".into())))
    }

    async fn close(&self) {
        self.end();
    }
}

/// Counts and hands out the sockets the registry opens.
#[derive(Clone, Default)]
struct Sockets {
    opened: Arc<Mutex<Vec<Arc<TargetSocket>>>>,
    replay: Vec<&'static str>,
}

impl Sockets {
    fn count(&self) -> usize {
        self.opened.lock().unwrap().len()
    }

    fn last(&self) -> Arc<TargetSocket> {
        self.opened.lock().unwrap().last().unwrap().clone()
    }

    fn sessions(&self, clock: SharedClock) -> ReactNativeInspectorSessions {
        let sockets = self.clone();
        ReactNativeInspectorSessions::new(
            Arc::new(move |_, _| {
                let socket = Arc::new(TargetSocket::new(sockets.replay.clone()));
                sockets.opened.lock().unwrap().push(socket.clone());
                Ok(CdpConnection::new(socket))
            }),
            Duration::from_secs(30),
            clock,
        )
    }

    fn real_time_sessions(&self) -> ReactNativeInspectorSessions {
        self.sessions(ContinuousRuntimeClock::shared())
    }
}

fn target(id: &str) -> MetroTarget {
    let app = "com.example.app";
    MetroTarget {
        id: id.into(),
        title: format!("{app} (iPhone 17 Pro)"),
        description: "React Native Bridgeless [C++ connection]".into(),
        app_id: Some(app.into()),
        device_name: Some("iPhone 17 Pro".into()),
        logical_device_id: Some("d25db2ae".into()),
        web_socket_debugger_url: "ws://127.0.0.1:8082/inspector/debug?device=d25db2ae&page=1".into(),
        capabilities: ReactNativeTargetCapabilities {
            supports_multiple_debuggers: false,
            native_page_reloads: true,
        },
    }
}

const NEW_DEBUGGER: &str = "[NEW_DEBUGGER_OPENED] New debugger opened for the same app instance";

fn metro() -> MetroEndpoint {
    MetroEndpoint::new(8082)
}

/// Lets the session's tasks run until `condition` holds.
async fn until(condition: impl Fn() -> bool) {
    for _ in 0..10_000 {
        if condition() {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("the condition never held");
}

#[tokio::test]
async fn readers_share_one_socket_that_closes_a_grace_after_the_last_lease() {
    let sockets = Sockets::default();
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let sessions = sockets.sessions(clock.clone());
    let logs = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    let components = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    assert_eq!(sockets.count(), 1);

    components.close().await;
    logs.close().await;
    clock.wait_for_pending_sleeps(1).await;
    assert_eq!(sessions.open_session_count(), 1);
    clock.advance_by(30_000_000_000);
    until(|| sessions.open_session_count() == 0).await;

    let _again = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    assert_eq!(sockets.count(), 2);
}

#[tokio::test]
async fn a_lease_taken_within_the_grace_keeps_the_same_socket() {
    let sockets = Sockets::default();
    let sessions = sockets.sessions(Arc::new(FakeRuntimeClock::new(0)));
    sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap().close().await;
    let _lease = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    assert_eq!(sockets.count(), 1);
}

#[tokio::test]
async fn every_lease_sees_the_console_so_far_as_its_own_replay() {
    let sockets = Sockets { replay: vec!["first", "second"], ..Sockets::default() };
    let sessions = sockets.real_time_sessions();
    let follow = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    let mut follow_events = follow.subscribe(64).await;
    let (_, follow_replay) = follow.call_marking_events("Runtime.enable", json!({})).await.unwrap();
    assert_eq!(follow_replay, 2);

    sockets.last().console("live");
    sockets.last().network();

    // The follower got its history, then the live events numbered after it.
    let mut followed = Vec::new();
    while followed.len() < 4 {
        let event = follow_events.next().await.unwrap();
        followed.push((event.method, event.sequence));
    }
    assert_eq!(followed.iter().map(|(_, sequence)| *sequence).collect::<Vec<_>>(), [1, 2, 3, 4]);
    assert_eq!(followed[3].0, "Network.requestWillBeSent");

    // A backfill that comes later reads the console as history, like a new session would.
    let backfill = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    let mut backfill_events = backfill.subscribe(64).await;
    assert_eq!(backfill.call_marking_events("Runtime.enable", json!({})).await.unwrap().1, 3);
    let mut history = Vec::new();
    while history.len() < 3 {
        history.push(backfill_events.next().await.unwrap().sequence);
    }
    assert_eq!(history, [1, 2, 3]);

    // Runtime.enable went to the app once, however many leases asked.
    let enables = sockets.last().methods.lock().unwrap().iter().filter(|m| *m == "Runtime.enable").count();
    assert_eq!(enables, 1);
}

#[tokio::test]
async fn another_debugger_displaces_the_app_until_reconnect() {
    let sockets = Sockets::default();
    let sessions = sockets.real_time_sessions();
    let logs = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    let mut events = logs.subscribe(64).await;

    sockets.last().end_with_new_debugger();
    while events.next().await.is_some() {}
    until(|| sessions.displacement(&target("d25db2ae-1")).is_some()).await;
    assert_eq!(sessions.displacement(&target("d25db2ae-1")).as_deref(), Some(NEW_DEBUGGER));

    match sessions.lease(&target("d25db2ae-1"), &metro()).await {
        Err(ReactNativeInspectorError::Trail(error)) => {
            assert!(error.details.iter().any(|d| d.key == "reason" && d.value == "inspector_displaced"));
        }
        other => panic!("a displaced app gives no lease: {:?}", other.err()),
    }
    assert_eq!(sockets.count(), 1);

    sessions.clear_displacement(&target("d25db2ae-1"));
    let _again = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    assert_eq!(sockets.count(), 2);
}

#[tokio::test]
async fn displacement_and_reconnect_each_signal() {
    let sockets = Sockets::default();
    let sessions = sockets.real_time_sessions();
    let mut changes = sessions.displacement_changes();
    let logs = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    let mut events = logs.subscribe(64).await;

    sockets.last().end_with_new_debugger();
    while events.next().await.is_some() {}
    assert!(changes.next().await.is_some());
    assert_eq!(sessions.displacement(&target("d25db2ae-1")).as_deref(), Some(NEW_DEBUGGER));

    sessions.clear_displacement(&target("d25db2ae-1"));
    assert!(changes.next().await.is_some());
    assert_eq!(sessions.displacement(&target("d25db2ae-1")), None);
}

#[tokio::test]
async fn an_app_that_relaunched_gets_a_new_session() {
    let sockets = Sockets::default();
    let sessions = sockets.real_time_sessions();
    let _first = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    sockets.last().end();
    until(|| sessions.open_session_count() == 0).await;
    // A socket that just ended is not a displacement.
    assert_eq!(sessions.displacement(&target("d25db2ae-1")), None);

    let _second = sessions.lease(&target("d25db2ae-2"), &metro()).await.unwrap();
    assert_eq!(sockets.count(), 2);
}

#[tokio::test]
async fn a_released_lease_reads_nothing_more() {
    let sessions = Sockets::default().real_time_sessions();
    let lease = sessions.lease(&target("d25db2ae-1"), &metro()).await.unwrap();
    lease.close().await;
    assert!(matches!(lease.call("Runtime.evaluate", json!({})).await, Err(CdpError::Closed(_))));
}
