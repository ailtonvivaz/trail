use async_trait::async_trait;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{Mutex, mpsc};
use trail_base::testing::FakeRuntimeClock;
use trail_react_native::{
    CdpCloseCause, CdpConnection, CdpError, CdpSession, CdpTransport, CdpTransportClosed, CdpTransportError,
};

type Frame = Result<String, CdpTransportError>;
type Reply = Box<dyn Fn(i64, &str) -> Option<String> + Send + Sync>;

/// Scripted socket: answers each request through `reply`, pushes events on demand, can drop.
struct FakeSocket {
    sender: mpsc::UnboundedSender<Frame>,
    inbox: Mutex<mpsc::UnboundedReceiver<Frame>>,
    reply: Reply,
}

impl FakeSocket {
    fn new(reply: impl Fn(i64, &str) -> Option<String> + Send + Sync + 'static) -> Arc<Self> {
        let (sender, inbox) = mpsc::unbounded_channel();
        Arc::new(Self { sender, inbox: Mutex::new(inbox), reply: Box::new(reply) })
    }

    fn answering_everything() -> Arc<Self> {
        Self::new(|id, _| Some(format!(r#"{{"id":{id},"result":{{}}}}"#)))
    }

    fn push(&self, frame: &str) {
        self.sender.send(Ok(frame.to_owned())).unwrap();
    }

    fn drop_with(&self, error: CdpTransportError) {
        self.sender.send(Err(error)).unwrap();
    }

    fn lose(&self) {
        self.drop_with(CdpTransportError::Failed("the connection was lost".into()));
    }
}

#[async_trait]
impl CdpTransport for FakeSocket {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let object: Value = serde_json::from_str(&text).unwrap();
        let answer = (self.reply)(object["id"].as_i64().unwrap(), object["method"].as_str().unwrap());
        if let Some(answer) = answer {
            self.push(&answer);
        }
        Ok(())
    }

    async fn receive(&self) -> Frame {
        // Frames already received are read before the close, as on a real socket.
        self.inbox.lock().await.recv().await.unwrap_or(Err(CdpTransportError::Failed("closed".into())))
    }

    async fn close(&self) {
        // The receiver may be gone already.
        let _ = self.sender.send(Err(CdpTransportError::Failed("closed".into())));
    }
}

#[tokio::test]
async fn a_call_returns_its_own_result_matched_by_id() {
    let socket = FakeSocket::new(|id, method| {
        Some(if method == "Runtime.evaluate" {
            format!(r#"{{"id":{id},"result":{{"result":{{"type":"number","value":2}}}}}}"#)
        } else {
            format!(r#"{{"id":{id},"result":{{}}}}"#)
        })
    });
    let cdp = CdpConnection::new(socket);
    let result = cdp.call("Runtime.evaluate", json!({})).await.unwrap();
    assert_eq!(result["result"]["value"], 2);
}

#[tokio::test]
async fn a_cdp_error_surfaces_as_remote() {
    let socket = FakeSocket::new(|id, _| {
        Some(format!(
            r#"{{"id":{id},"error":{{"code":-32601,"message":"Unsupported method 'Network.enable'"}}}}"#
        ))
    });
    let cdp = CdpConnection::new(socket);
    assert_eq!(
        cdp.call("Network.enable", json!({})).await,
        Err(CdpError::Remote { code: -32601, message: "Unsupported method 'Network.enable'".into() })
    );
}

async fn methods(mut events: trail_base::EventStream<trail_react_native::CdpEvent>) -> Vec<String> {
    let mut methods = Vec::new();
    while let Some(event) = events.next().await {
        methods.push(event.method);
    }
    methods
}

#[tokio::test]
async fn events_stream_out_and_the_stream_ends_when_the_socket_drops() {
    let socket = FakeSocket::answering_everything();
    let cdp = CdpConnection::new(socket.clone());
    cdp.call("Network.enable", json!({})).await.unwrap();
    let events = cdp.subscribe(16).await;
    socket.push(r#"{"method":"Network.requestWillBeSent","params":{"requestId":"2"}}"#);
    socket.lose();
    assert_eq!(methods(events).await, ["Network.requestWillBeSent"]);
    assert!(cdp.is_closed());
    // A dropped socket ends the session, it is not a displacement.
    assert!(matches!(cdp.close_cause(), Some(CdpCloseCause::Ended(_))));
    assert!(matches!(cdp.call("Runtime.enable", json!({})).await, Err(CdpError::Closed(_))));
}

#[tokio::test]
async fn every_reader_of_a_shared_session_gets_every_event() {
    let socket = FakeSocket::answering_everything();
    let cdp = CdpConnection::new(socket.clone());
    cdp.call("Runtime.enable", json!({})).await.unwrap();
    let logs = cdp.subscribe(16).await;
    let network = cdp.subscribe(16).await;
    socket.push(r#"{"method":"Runtime.consoleAPICalled","params":{}}"#);
    socket.push(r#"{"method":"Network.requestWillBeSent","params":{}}"#);
    socket.lose();
    let seen_by_logs = methods(logs).await;
    assert_eq!(seen_by_logs, ["Runtime.consoleAPICalled", "Network.requestWillBeSent"]);
    assert_eq!(methods(network).await, seen_by_logs);
    // A reader that comes after the end gets a finished stream, not a hang.
    assert!(methods(cdp.subscribe(16).await).await.is_empty());
}

#[tokio::test]
async fn another_debugger_taking_the_app_is_told_apart_from_a_socket_that_ended() {
    let socket = FakeSocket::answering_everything();
    let cdp = CdpConnection::new(socket.clone());
    cdp.call("Runtime.enable", json!({})).await.unwrap();
    let events = cdp.subscribe(16).await;
    let reason = "[NEW_DEBUGGER_OPENED] New debugger opened for the same app instance";
    socket.drop_with(CdpTransportError::Closed(CdpTransportClosed { code: 1000, reason: reason.into() }));
    methods(events).await;
    assert_eq!(cdp.close_cause(), Some(CdpCloseCause::Displaced(reason.into())));
}

#[tokio::test]
async fn trail_closing_the_session_is_its_own_cause() {
    let cdp = CdpConnection::new(FakeSocket::answering_everything());
    cdp.call("Runtime.enable", json!({})).await.unwrap();
    cdp.close().await;
    assert_eq!(cdp.close_cause(), Some(CdpCloseCause::ClosedByTrail));
}

#[tokio::test]
async fn a_call_nobody_answers_times_out_instead_of_hanging() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let cdp = CdpConnection::with_timeout(FakeSocket::new(|_, _| None), Duration::from_secs(5), clock.clone());
    let call = tokio::spawn(async move { cdp.call("Network.getResponseBody", json!({})).await });
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(5_000_000_000);
    assert_eq!(call.await.unwrap(), Err(CdpError::TimedOut { method: "Network.getResponseBody".into() }));
}
