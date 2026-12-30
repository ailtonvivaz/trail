use std::collections::VecDeque;
use std::future::Future;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Waker};
use std::time::Duration;

use async_trait::async_trait;
use serde::Deserialize;
use serde_json::Value;
use tokio::sync::{Notify, watch};
use trail_api::ClientKind;
use trail_base::RuntimeClock as _;
use trail_base::testing::FakeRuntimeClock;

use super::live_connection::{ObservationConnector, ObservationOpening, TrailLiveConnection, TrailObservationStream};
use super::mailbox::Mailbox;
use super::socket::SystemObservationSocketFactory;
use super::socket::{ObservationSocket, ObservationSocketFactory, ObservationSocketMessage, connect_failure};
use super::topic::{TrailObservationPayloadKey, TrailObservationTopic, TrailObserved};
use crate::lifecycle::CLIENT_BUILD_REPLACED_REASON;
use crate::wire::SocketConnectFailure;
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

#[derive(Deserialize)]
struct Probe {
    n: i64,
}

fn probe(name: &'static str) -> TrailObservationTopic<i64> {
    TrailObservationTopic::mapped(name, None, Default::default(), |probe: Probe| Ok(probe.n))
}

/// Fails the test instead of hanging it when something awaited never happens.
async fn within<T>(what: &str, future: impl Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(30), future).await.unwrap_or_else(|_| panic!("timed out: {what}"))
}

struct FakeLiveSocket {
    sent: watch::Sender<Vec<String>>,
    inbox: Mutex<VecDeque<TrailClientResult<ObservationSocketMessage>>>,
    arrived: Notify,
    closed: watch::Sender<bool>,
}

fn closed_error() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Cancelled, "closed")
}

impl FakeLiveSocket {
    fn empty() -> Arc<Self> {
        Arc::new(Self {
            sent: watch::Sender::new(Vec::new()),
            inbox: Mutex::default(),
            arrived: Notify::new(),
            closed: watch::Sender::new(false),
        })
    }

    /// A socket whose first message is the welcome.
    fn new() -> Arc<Self> {
        let socket = Self::empty();
        socket.push(&welcome());
        socket
    }

    fn deliver(&self, result: TrailClientResult<ObservationSocketMessage>) {
        self.inbox.lock().unwrap().push_back(result);
        self.arrived.notify_one();
    }

    fn push(&self, text: &str) {
        self.deliver(Ok(ObservationSocketMessage::Text(text.to_owned())));
    }

    fn fail(&self) {
        self.deliver(Err(TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "drop").retryable(true)));
    }

    fn sent(&self) -> Vec<String> {
        self.sent.borrow().clone()
    }

    fn sent_of(&self, kind: &str) -> Vec<Value> {
        self.sent()
            .iter()
            .map(|text| serde_json::from_str::<Value>(text).unwrap())
            .filter(|message| message["type"] == kind)
            .collect()
    }

    async fn wait_for_sent(&self, kind: &str, count: usize) -> Vec<Value> {
        let mut sent = self.sent.subscribe();
        let marker = format!("\"{kind}\"");
        within(kind, sent.wait_for(|texts| texts.iter().filter(|text| text.contains(&marker)).count() >= count))
            .await
            .unwrap();
        self.sent_of(kind)
    }

    /// The wire id the connection gave each topic.
    async fn wire_id(&self, topic: &str, subscribes: usize) -> String {
        let messages = self.wait_for_sent("observe.subscribe", subscribes).await;
        let message = messages.iter().find(|message| message["topic"] == topic).unwrap();
        message["id"].as_str().unwrap().to_owned()
    }

    async fn wait_until_closed(&self) {
        within("socket closed", self.closed.subscribe().wait_for(|closed| *closed)).await.unwrap();
    }
}

#[async_trait]
impl ObservationSocket for FakeLiveSocket {
    async fn send(&self, text: String) -> TrailClientResult<()> {
        self.sent.send_modify(|sent| sent.push(text));
        Ok(())
    }

    async fn receive(&self) -> TrailClientResult<ObservationSocketMessage> {
        loop {
            if let Some(result) = self.inbox.lock().unwrap().pop_front() {
                return result;
            }
            if *self.closed.borrow() {
                return Err(closed_error());
            }
            self.arrived.notified().await;
        }
    }

    async fn close(&self) {
        self.closed.send_replace(true);
        self.arrived.notify_one();
    }
}

#[derive(Default)]
struct FakeConnector {
    sockets: Mutex<VecDeque<Arc<FakeLiveSocket>>>,
    connects: AtomicUsize,
    paths: Mutex<Vec<String>>,
    client_name: Option<String>,
}

impl FakeConnector {
    fn new(sockets: &[Arc<FakeLiveSocket>]) -> Arc<Self> {
        Arc::new(Self { sockets: Mutex::new(sockets.iter().cloned().collect()), ..Self::default() })
    }

    fn connects(&self) -> usize {
        self.connects.load(Ordering::SeqCst)
    }

    fn connector(self: &Arc<Self>) -> ObservationConnector {
        let fake = self.clone();
        Arc::new(move |_, path| {
            let fake = fake.clone();
            Box::pin(async move {
                fake.connects.fetch_add(1, Ordering::SeqCst);
                fake.paths.lock().unwrap().push(path.to_owned());
                let socket = fake.sockets.lock().unwrap().pop_front().ok_or_else(|| {
                    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "no daemon").retryable(true)
                })?;
                let endpoint = endpoint().naming(fake.client_name.clone());
                Ok(ObservationOpening { socket, endpoint })
            })
        })
    }
}

fn endpoint() -> DaemonEndpoint {
    DaemonEndpoint {
        base_url: "http://127.0.0.1:43123".to_owned(),
        canonical_host: "127.0.0.1:43123".to_owned(),
        bearer_token: "live-token".to_owned(),
        daemon_boot_id: "daemon-live-test".to_owned(),
        process_id: 60,
        protocol_version: trail_api::ProtocolVersion::CURRENT,
        client_name: None,
    }
}

fn connection_with(connector: ObservationConnector, clock: &Arc<FakeRuntimeClock>) -> Arc<TrailLiveConnection> {
    let factory: Arc<dyn ObservationSocketFactory> = Arc::new(SystemObservationSocketFactory);
    Arc::new(TrailLiveConnection::with_dependencies(
        ClientKind::Cli,
        "cli-live-test",
        factory,
        clock.clone(),
        0.0,
        connector,
    ))
}

fn connection(connector: &Arc<FakeConnector>) -> (Arc<TrailLiveConnection>, Arc<FakeRuntimeClock>) {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    (connection_with(connector.connector(), &clock), clock)
}

/// Waits for the backoff sleep of `milliseconds` from now and ends it.
async fn elapse(clock: &FakeRuntimeClock, milliseconds: u64) {
    let deadline = clock.now() + milliseconds * 1_000_000;
    within("backoff sleep", clock.advance_to_sleep_until(deadline)).await;
}

async fn next<V>(stream: &mut TrailObservationStream<V>) -> Option<TrailClientResult<TrailObserved<V>>> {
    within("next element", stream.next()).await
}

async fn element<V>(stream: &mut TrailObservationStream<V>) -> TrailObserved<V> {
    next(stream).await.expect("the stream ended").expect("the stream failed")
}

async fn failure<V: std::fmt::Debug>(stream: &mut TrailObservationStream<V>) -> TrailClientError {
    next(stream).await.expect("the stream ended").expect_err("the stream should fail")
}

fn value(value: i64, revision: u64) -> TrailObserved<i64> {
    TrailObserved::Value { value, revision }
}

fn welcome() -> String {
    let version = trail_api::ProtocolVersion::CURRENT;
    format!(
        r#"{{"type":"observe.welcome","version":{{"major":{},"minor":{}}},"daemonBootId":"boot","topics":[],"limits":{{"maximumSubscriptions":1024,"maximumMessageBytes":1048576,"maximumServerMessageBytes":16777216}}}}"#,
        version.major, version.minor
    )
}

fn subscribed(id: &str, epoch: &str, revision: u64, n: i64) -> String {
    format!(
        r#"{{"type":"observe.subscribed","id":"{id}","topic":"probe","class":"state","epoch":"{epoch}","revision":{revision},"value":{{"n":{n}}}}}"#
    )
}

fn state(id: &str, revision: u64, n: i64) -> String {
    format!(
        r#"{{"type":"observe.state","id":"{id}","revision":{revision},"observedAtMonotonicNanoseconds":1,"value":{{"n":{n}}}}}"#
    )
}

const RETRYABLE_ERROR: &str = r#"{"code":"daemon_unavailable","message":"The daemon is shutting down.","retryable":true,"correlationId":"corr","details":[],"causes":[]}"#;
const ERROR: &str = r#"{"code":"invalid_argument","message":"Rejected.","retryable":false,"correlationId":"corr","details":[],"causes":[]}"#;

fn assert_stale<V: std::fmt::Debug>(element: TrailObserved<V>) -> TrailClientError {
    match element {
        TrailObserved::Stale(error) => error,
        other => panic!("expected Stale, got {other:?}"),
    }
}

#[tokio::test]
async fn backoff_doubles_from_100_ms_and_stops_at_5_s() {
    let connector = FakeConnector::new(&[]);
    let (connection, clock) = connection(&connector);
    let _stream = connection.stream(probe("probe"));
    for delay in [100, 200, 400, 800, 1_600, 3_200, 5_000, 5_000] {
        elapse(&clock, delay).await;
    }
}

#[tokio::test]
async fn the_hello_carries_the_client_name_only_when_it_has_one() {
    let named = FakeLiveSocket::new();
    let connector = Arc::new(FakeConnector {
        sockets: Mutex::new(VecDeque::from([named.clone()])),
        client_name: Some("Claude Code".to_owned()),
        ..FakeConnector::default()
    });
    let (named_connection, _) = connection(&connector);
    let _first = named_connection.stream(probe("probe"));
    named.wait_for_sent("observe.subscribe", 1).await;
    let hello = named.sent_of("observe.hello").remove(0);
    assert_eq!(hello["client"]["name"], "Claude Code");
    assert_eq!(hello["client"]["instanceId"], "cli-live-test");
    assert_eq!(hello["client"]["kind"], "cli");

    let anonymous = FakeLiveSocket::new();
    let (anonymous_connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&anonymous)));
    let _second = anonymous_connection.stream(probe("probe"));
    anonymous.wait_for_sent("observe.subscribe", 1).await;
    assert!(!anonymous.sent()[0].contains("\"name\""));
}

#[tokio::test]
async fn a_snapshot_arrives_first_then_each_change_with_its_revision() {
    let socket = FakeLiveSocket::new();
    let connector = FakeConnector::new(std::slice::from_ref(&socket));
    let (connection, _) = connection(&connector);
    let mut stream = connection.stream(probe("probe"));

    let subscribe = socket.wait_for_sent("observe.subscribe", 1).await.remove(0);
    assert!(socket.sent()[0].contains("\"observe.hello\""));
    assert_eq!(subscribe["topic"], "probe");
    assert!(subscribe.get("resume").is_none());
    socket.push(&subscribed("s1", "e1", 1, 10));
    assert_eq!(element(&mut stream).await, value(10, 1));
    socket.push(&state("s1", 2, 11));
    assert_eq!(element(&mut stream).await, value(11, 2));
    assert_eq!(*connector.paths.lock().unwrap(), ["/v0/observations"]);
}

#[tokio::test]
async fn two_topics_share_one_socket() {
    let socket = FakeLiveSocket::new();
    let connector = FakeConnector::new(std::slice::from_ref(&socket));
    let (connection, _) = connection(&connector);
    let mut first = connection.stream(probe("a"));
    let mut second = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    let b = socket.wire_id("b", 2).await;
    socket.push(&subscribed(&a, "e1", 1, 1));
    socket.push(&subscribed(&b, "e1", 1, 2));
    assert_eq!(element(&mut first).await, value(1, 1));
    assert_eq!(element(&mut second).await, value(2, 1));
    assert_eq!(connector.connects(), 1);
}

#[tokio::test]
async fn a_dropped_socket_yields_stale_then_the_resubscribe_resumes_from_the_cursor() {
    let first = FakeLiveSocket::new();
    let second = FakeLiveSocket::new();
    let connector = FakeConnector::new(&[first.clone(), second.clone()]);
    let (connection, clock) = connection(&connector);
    let mut stream = connection.stream(probe("probe"));

    first.wait_for_sent("observe.subscribe", 1).await;
    first.push(&subscribed("s1", "e1", 3, 1));
    assert_eq!(element(&mut stream).await, value(1, 3));

    first.fail();
    assert_stale(element(&mut stream).await);
    elapse(&clock, 100).await;
    let resubscribe = second.wait_for_sent("observe.subscribe", 1).await.remove(0);
    assert_eq!(resubscribe["resume"], serde_json::json!({"epoch": "e1", "revision": 3}));
    second.push(&subscribed("s1", "e1", 4, 2));
    assert_eq!(element(&mut stream).await, value(2, 4));
    assert_eq!(connector.connects(), 2);
}

#[tokio::test]
async fn a_reconnect_resubscribes_in_creation_order_s2_before_s10() {
    let first = FakeLiveSocket::new();
    let second = FakeLiveSocket::new();
    let (connection, clock) = connection(&FakeConnector::new(&[first.clone(), second.clone()]));
    let names = ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8", "t9"];
    let _streams: Vec<_> = names.iter().map(|name| connection.stream(probe(name))).collect();

    first.wait_for_sent("observe.subscribe", 10).await;
    first.fail();
    elapse(&clock, 100).await;
    let resent: Vec<String> = second
        .wait_for_sent("observe.subscribe", 10)
        .await
        .iter()
        .map(|message| message["id"].as_str().unwrap().to_owned())
        .collect();
    let expected: Vec<String> = (1..=10).map(|number| format!("s{number}")).collect();
    assert_eq!(resent, expected);
}

#[tokio::test]
async fn an_unchanged_resubscribe_after_stale_yields_current_once_and_the_next_change_follows() {
    let first = FakeLiveSocket::new();
    let second = FakeLiveSocket::new();
    let (connection, clock) = connection(&FakeConnector::new(&[first.clone(), second.clone()]));
    let mut stream = connection.stream(probe("probe"));

    first.wait_for_sent("observe.subscribe", 1).await;
    first.push(&subscribed("s1", "e1", 3, 1));
    assert_eq!(element(&mut stream).await, value(1, 3));
    first.fail();
    assert_stale(element(&mut stream).await);
    elapse(&clock, 100).await;
    second.wait_for_sent("observe.subscribe", 1).await;
    second.push(r#"{"type":"observe.subscribed","id":"s1","topic":"probe","class":"state","epoch":"e1","revision":3,"unchanged":true}"#);
    assert_eq!(element(&mut stream).await, TrailObserved::Current);
    second.push(&state("s1", 4, 2));
    assert_eq!(element(&mut stream).await, value(2, 4));
}

#[tokio::test]
async fn a_per_subscription_error_finishes_only_that_stream() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut failing = connection.stream(probe("a"));
    let mut healthy = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    let b = socket.wire_id("b", 2).await;
    socket.push(&format!(
        r#"{{"type":"observe.unsubscribed","id":"{a}","reason":"error","error":{{"code":"device_not_found","message":"No such device.","retryable":false,"correlationId":"corr","details":[],"causes":[]}}}}"#
    ));
    socket.push(&subscribed(&b, "e1", 1, 5));
    assert_eq!(failure(&mut failing).await.code, TrailClientErrorCode::DeviceNotFound);
    assert!(next(&mut failing).await.is_none());
    assert_eq!(element(&mut healthy).await, value(5, 1));
    socket.push(&state(&b, 2, 6));
    assert_eq!(element(&mut healthy).await, value(6, 2));
}

#[tokio::test]
async fn a_subscription_the_daemon_ends_for_a_gone_device_finishes_normally() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut stream = connection.stream(probe("probe"));

    socket.wait_for_sent("observe.subscribe", 1).await;
    socket.push(r#"{"type":"observe.unsubscribed","id":"s1","reason":"deviceGone"}"#);
    assert!(next(&mut stream).await.is_none());
    socket.wait_until_closed().await;
}

#[tokio::test]
async fn a_client_whose_build_was_replaced_on_disk_stops_for_good() {
    let attempts = Arc::new(AtomicUsize::new(0));
    let counted = attempts.clone();
    let connector: ObservationConnector = Arc::new(move |_, _| {
        counted.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Err(TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "rebuilt")
                .detail("reason", CLIENT_BUILD_REPLACED_REASON))
        })
    });
    let connection = connection_with(connector, &Arc::new(FakeRuntimeClock::new(0)));
    let mut stream = connection.stream(probe("probe"));

    let error = failure(&mut stream).await;

    assert_eq!(error.detail_value("reason"), Some("client_build_replaced"));
    assert_eq!(attempts.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn the_last_subscriber_leaving_unsubscribes_and_closes_the_socket() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut stream = connection.stream(probe("probe"));

    socket.wait_for_sent("observe.subscribe", 1).await;
    socket.push(&subscribed("s1", "e1", 1, 1));
    assert_eq!(element(&mut stream).await, value(1, 1));
    drop(stream);
    socket.wait_until_closed().await;
    assert_eq!(socket.sent_of("observe.unsubscribe")[0]["id"], "s1");
}

#[tokio::test]
async fn a_subscription_after_the_last_one_left_opens_a_new_socket() {
    let first = FakeLiveSocket::new();
    let second = FakeLiveSocket::new();
    let connector = FakeConnector::new(&[first.clone(), second.clone()]);
    let (connection, _) = connection(&connector);
    let stream = connection.stream(probe("probe"));
    first.wait_for_sent("observe.subscribe", 1).await;
    drop(stream);
    first.wait_until_closed().await;

    let _again = connection.stream(probe("probe"));
    assert_eq!(second.wait_for_sent("observe.subscribe", 1).await[0]["id"], "s2");
    assert_eq!(connector.connects(), 2);
}

#[tokio::test]
async fn a_flow_reports_dropped_events_resync_and_ordered_events() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut stream = connection.stream(probe("crashes"));

    socket.wait_for_sent("observe.subscribe", 1).await;
    socket.push(r#"{"type":"observe.subscribed","id":"s1","topic":"crashes","class":"flow","epoch":"e1","offset":40,"resync":true}"#);
    assert_eq!(element(&mut stream).await, TrailObserved::Resynchronized);
    socket.push(r#"{"type":"observe.event","id":"s1","offset":41,"event":{"n":7}}"#);
    assert_eq!(element(&mut stream).await, TrailObserved::Event { value: 7, offset: 41 });
    socket.push(r#"{"type":"observe.dropped","id":"s1","count":3,"reason":"subscriberBuffer"}"#);
    assert_eq!(element(&mut stream).await, TrailObserved::Dropped { count: 3 });
}

#[tokio::test]
async fn an_error_with_an_id_rejects_a_pending_subscribe_and_finishes_only_that_stream() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut rejected = connection.stream(probe("a"));
    let mut healthy = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    let b = socket.wire_id("b", 2).await;
    socket.push(&format!(r#"{{"type":"observe.error","id":"{a}","error":{ERROR}}}"#));
    socket.push(&subscribed(&b, "e1", 1, 5));
    assert_eq!(failure(&mut rejected).await.code, TrailClientErrorCode::InvalidArgument);
    assert_eq!(element(&mut healthy).await, value(5, 1));
}

#[tokio::test]
async fn an_error_with_an_id_that_matches_nothing_pending_is_not_fatal() {
    let socket = FakeLiveSocket::new();
    let connector = FakeConnector::new(std::slice::from_ref(&socket));
    let (connection, _) = connection(&connector);
    let mut stream = connection.stream(probe("probe"));

    socket.wait_for_sent("observe.subscribe", 1).await;
    socket.push(&subscribed("s1", "e1", 1, 1));
    assert_eq!(element(&mut stream).await, value(1, 1));
    socket.push(&format!(r#"{{"type":"observe.error","id":"s1","error":{ERROR}}}"#));
    socket.push(&format!(r#"{{"type":"observe.error","id":"unknown","error":{ERROR}}}"#));
    socket.push(&state("s1", 2, 2));
    assert_eq!(element(&mut stream).await, value(2, 2));
    assert_eq!(connector.connects(), 1);
}

#[tokio::test]
async fn an_error_without_an_id_is_fatal_for_the_connection_stale_then_reconnect() {
    let first = FakeLiveSocket::new();
    let second = FakeLiveSocket::new();
    let (connection, clock) = connection(&FakeConnector::new(&[first.clone(), second.clone()]));
    let mut stream = connection.stream(probe("probe"));

    first.wait_for_sent("observe.subscribe", 1).await;
    first.push(&format!(r#"{{"type":"observe.error","error":{ERROR}}}"#));
    assert_stale(element(&mut stream).await);
    first.wait_until_closed().await;
    elapse(&clock, 100).await;
    second.wait_for_sent("observe.subscribe", 1).await;
}

#[tokio::test]
async fn source_ended_is_not_the_end_one_stale_a_resubscribe_on_the_same_socket_then_the_new_value() {
    let socket = FakeLiveSocket::new();
    let connector = FakeConnector::new(std::slice::from_ref(&socket));
    let (connection, clock) = connection(&connector);
    let mut stream = connection.stream(probe("probe"));

    socket.wait_for_sent("observe.subscribe", 1).await;
    socket.push(&subscribed("s1", "e1", 3, 1));
    assert_eq!(element(&mut stream).await, value(1, 3));

    socket.push(r#"{"type":"observe.unsubscribed","id":"s1","reason":"sourceEnded"}"#);
    assert!(assert_stale(element(&mut stream).await).retryable);
    elapse(&clock, 100).await;
    let resubscribe = socket.wait_for_sent("observe.subscribe", 2).await.remove(1);
    assert_eq!(resubscribe["id"], "s1");
    assert_eq!(resubscribe["resume"]["revision"], 3);
    socket.push(&subscribed("s1", "e2", 9, 2));
    assert_eq!(element(&mut stream).await, value(2, 9));
    assert_eq!(connector.connects(), 1);
}

#[tokio::test]
async fn a_retryable_error_resubscribes_that_stream_only_and_the_healthy_one_keeps_flowing() {
    let socket = FakeLiveSocket::new();
    let connector = FakeConnector::new(std::slice::from_ref(&socket));
    let (connection, clock) = connection(&connector);
    let mut retried = connection.stream(probe("a"));
    let mut healthy = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    let b = socket.wire_id("b", 2).await;
    socket.push(&subscribed(&a, "e1", 1, 1));
    socket.push(&subscribed(&b, "e1", 1, 5));
    assert_eq!(element(&mut retried).await, value(1, 1));
    assert_eq!(element(&mut healthy).await, value(5, 1));

    socket.push(&format!(r#"{{"type":"observe.unsubscribed","id":"{a}","reason":"error","error":{RETRYABLE_ERROR}}}"#));
    let error = assert_stale(element(&mut retried).await);
    assert_eq!(error.code, TrailClientErrorCode::DaemonUnavailable);
    elapse(&clock, 100).await;
    socket.wait_for_sent("observe.subscribe", 3).await;
    socket.push(&state(&b, 2, 6));
    assert_eq!(element(&mut healthy).await, value(6, 2));
    socket.push(&subscribed(&a, "e2", 7, 2));
    assert_eq!(element(&mut retried).await, value(2, 7));
    assert_eq!(connector.connects(), 1);
}

#[tokio::test]
async fn unread_state_values_coalesce_to_the_newest_but_never_across_stale() {
    let socket = FakeLiveSocket::new();
    let (connection, clock) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut slow = connection.stream(probe("a"));
    let mut marker = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    let b = socket.wire_id("b", 2).await;
    socket.push(&subscribed(&a, "e1", 1, 1));
    socket.push(&state(&a, 2, 2));
    socket.push(&state(&a, 3, 3));
    socket.push(&format!(r#"{{"type":"observe.unsubscribed","id":"{a}","reason":"sourceEnded"}}"#));
    elapse(&clock, 100).await;
    socket.wait_for_sent("observe.subscribe", 3).await;
    socket.push(&subscribed(&a, "e2", 8, 8));
    socket.push(&state(&a, 9, 9));
    // The connection handles messages in order: once `b` has its value, `a` has everything.
    socket.push(&subscribed(&b, "e1", 1, 100));
    assert_eq!(element(&mut marker).await, value(100, 1));

    assert_eq!(element(&mut slow).await, value(3, 3));
    assert_stale(element(&mut slow).await);
    assert_eq!(element(&mut slow).await, value(9, 9));
}

#[test]
fn the_mailbox_keeps_flow_elements_and_markers_in_order_and_replaces_only_a_trailing_value() {
    let mailbox = Mailbox::<i64>::new();
    let lost = TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "drop").retryable(true);
    mailbox.push(value(1, 1));
    mailbox.push(value(2, 2));
    mailbox.push(TrailObserved::Stale(lost.clone()));
    mailbox.push(TrailObserved::Current);
    mailbox.push(value(3, 3));
    mailbox.push(TrailObserved::Event { value: 7, offset: 1 });
    mailbox.push(TrailObserved::Event { value: 8, offset: 2 });
    mailbox.push(TrailObserved::Dropped { count: 2 });
    mailbox.finish(None);
    mailbox.push(value(4, 4));

    let mut context = Context::from_waker(Waker::noop());
    let mut drained = Vec::new();
    while let std::task::Poll::Ready(Some(element)) = mailbox.poll(&mut context) {
        drained.push(element.unwrap());
    }
    assert_eq!(
        drained,
        [
            value(2, 2),
            TrailObserved::Stale(lost),
            TrailObserved::Current,
            value(3, 3),
            TrailObserved::Event { value: 7, offset: 1 },
            TrailObserved::Event { value: 8, offset: 2 },
            TrailObserved::Dropped { count: 2 },
        ]
    );
}

#[tokio::test]
async fn the_retry_counter_resets_only_after_a_connection_proved_stable() {
    // Welcome then an immediate drop twice: the backoff keeps doubling. A connection that delivered
    // a subscription message before dropping starts over at 100 ms.
    let sockets: Vec<_> = (0..3)
        .map(|index| {
            let socket = FakeLiveSocket::new();
            if index == 2 {
                socket.push(&subscribed("s1", "e1", 1, 1));
            }
            socket.fail();
            socket
        })
        .collect();
    let (connection, clock) = connection(&FakeConnector::new(&sockets));
    let _stream = connection.stream(probe("probe"));

    for delay in [100, 200, 100] {
        elapse(&clock, delay).await;
    }
}

#[tokio::test]
async fn a_payload_that_does_not_decode_ends_that_stream_and_tells_the_daemon() {
    let socket = FakeLiveSocket::new();
    let (connection, _) = connection(&FakeConnector::new(std::slice::from_ref(&socket)));
    let mut broken = connection.stream(probe("a"));
    let mut healthy = connection.stream(probe("b"));

    let a = socket.wire_id("a", 2).await;
    socket.wire_id("b", 2).await;
    socket.push(&format!(r#"{{"type":"observe.state","id":"{a}","revision":1,"value":{{"n":"text"}}}}"#));
    assert_eq!(failure(&mut broken).await.detail_value("field"), Some("a"));
    assert_eq!(socket.wait_for_sent("observe.unsubscribe", 1).await[0]["id"], a.as_str());
    drop(broken);
    socket.push(&subscribed("s2", "e1", 1, 5));
    assert_eq!(element(&mut healthy).await, value(5, 1));
}

#[test]
fn an_upgrade_failure_says_what_the_daemon_answered() {
    use TrailClientErrorCode as Code;
    let mapped = |status| connect_failure(&SocketConnectFailure::Status(status));
    assert_eq!(mapped(401).code, Code::Unauthenticated);
    assert_eq!(mapped(403).code, Code::Forbidden);
    assert_eq!(mapped(426).code, Code::ProtocolMismatch);
    assert_eq!(mapped(503).code, Code::DaemonUnavailable);
    assert!(mapped(503).retryable);
    let transport = connect_failure(&SocketConnectFailure::Transport("refused".to_owned()));
    assert_eq!(transport.message, "The observation transport failed.");
    assert!(transport.retryable);
}

// Topic decoding.

#[test]
fn a_state_message_decodes_into_the_command_link_state() {
    let message = r#"{"type":"observe.state","topic":"commandLink","revision":3,"value":{
        "location":"/Users/dev/.local/bin/trail","state":"points_to_another_trail",
        "target":"/Applications/Trail.app/Contents/MacOS/trail","targetExists":false,
        "targetVersion":"1.4.0","channel":"app"}}"#;
    let topic = TrailObservationTopic::command_link();
    assert_eq!(topic.name, "commandLink");
    assert_eq!(topic.device_id, None);
    let state = topic.decode(message, TrailObservationPayloadKey::Value).unwrap();
    assert_eq!(state.state, trail_api::ObserveCommandLinkValueState::PointsToAnotherTrail);
    assert_eq!(state.target_exists, Some(false));
    assert_eq!(state.target_version.as_deref(), Some("1.4.0"));
    assert_eq!(state.channel, trail_api::ObserveCommandLinkValueChannel::App);
    assert_eq!(state.message, None);
}

#[test]
fn an_absent_link_carries_no_target() {
    let message = r#"{"value":{"state":"absent","channel":"standalone"}}"#;
    let state = TrailObservationTopic::command_link().decode(message, TrailObservationPayloadKey::Value).unwrap();
    assert_eq!(state.state, trail_api::ObserveCommandLinkValueState::Absent);
    assert_eq!(state.target, None);
    assert_eq!(state.location, None);
}

#[test]
fn a_payload_that_is_not_a_command_link_state_is_a_protocol_mismatch() {
    let message = r#"{"value":{"state":42}}"#;
    let error = TrailObservationTopic::command_link().decode(message, TrailObservationPayloadKey::Value).unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
}

#[test]
fn the_client_speaks_protocol_0_11() {
    assert_eq!(trail_api::ProtocolVersion::CURRENT, trail_api::ProtocolVersion { major: 0, minor: 11 });
}

#[test]
fn an_unavailable_reading_carries_its_error_and_a_reading_without_its_member_is_refused() {
    let topic = TrailObservationTopic::<super::TrailObservedReading<trail_api::DeviceFoldResponse>>::device_fold("d");
    let message = format!(r#"{{"value":{{"state":"unavailable","error":{ERROR}}}}}"#);
    let reading = topic.decode(&message, TrailObservationPayloadKey::Value).unwrap();
    assert_eq!(reading.value(), None);
    let missing = topic.decode(r#"{"value":{"state":"available"}}"#, TrailObservationPayloadKey::Value).unwrap_err();
    assert_eq!(missing.detail_value("field"), Some("fold"));
}

#[test]
fn equal_trees_share_one_key() {
    use trail_api::{AccessibilityTreeDetail as Detail, AccessibilityTreeLayer as Layer};
    let tree = |detail, include: &[Layer], interval| {
        TrailObservationTopic::accessibility_tree("d", detail, None, include, interval).parameters
    };
    assert!(tree(Detail::Standard, &[], Some(100)).is_empty());
    let full = tree(Detail::Full, &[Layer::System, Layer::Keyboard], Some(9_000));
    let pairs: Vec<(&str, &str)> = full.iter().map(|(key, value)| (key.as_str(), value.as_str())).collect();
    assert_eq!(pairs, [("detail", "full"), ("include", "keyboard,system"), ("intervalMs", "2000")]);
}

#[test]
fn saved_deep_links_of_another_application_are_refused() {
    let message = r#"{"value":{"applicationId":"com.example.other","links":[],"metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}}"#;
    let error = TrailObservationTopic::deep_links("com.example.app")
        .decode(message, TrailObservationPayloadKey::Value)
        .unwrap_err();
    assert_eq!(error.detail_value("field"), Some("applicationId"));
}

#[test]
fn a_microphone_event_keeps_its_time_a_number() {
    let topic = TrailObservationTopic::microphone("android-emulator:Pixel");
    let message = r#"{"type":"value","value":{"deviceId":"android-emulator:Pixel","supportedSources":["file"],
        "source":"off","injecting":false,"pending":false,"permission":"authorized","inputs":[],
        "history":[{"source":"file","kind":"selected","timestamp":1766513400.5}]}}"#;

    let state = topic.decode(message, TrailObservationPayloadKey::Value).unwrap();

    assert_eq!(state.history[0].timestamp, 1_766_513_400.5);
}
