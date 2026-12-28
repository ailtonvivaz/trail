//! The `/v0/observations` protocol of one connection, without a socket: the welcome, several
//! subscriptions, refusals, fatal errors, resume, device selectors and message limits.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::Serialize;
use serde_json::Value;
use trail_api::ProtocolVersion;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode,
    throwing_event_stream,
};
use trail_daemon::observations::{
    DaemonObservationChannelContext, ObservationFeed, ObservationHub, ObservationTopicDescriptor,
    ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed,
};
use trail_daemon::wire::{
    DaemonObservationChannelOutbound, DaemonObservationChannelProtocol, DaemonObservationChannelWireSession,
    DaemonObservationChannelWireSessionOptions, DaemonObservationDeviceResolver, ObservationFailure,
};
use trail_logging::{Area, Logger};
use trail_stream::ObservationTopicClass;

const BOOT_ID: &str = "boot-test";
const MAXIMUM_MESSAGE_BYTES: usize = 1_048_576;

#[derive(Debug, Clone, Serialize)]
struct Counter {
    value: i64,
}

#[derive(Debug, Clone, Serialize)]
struct Blob {
    text: String,
}

/// A state source the test sets by hand; every stream starts with the current value.
#[derive(Default)]
struct ScriptedStateSource {
    state: Mutex<(i64, Vec<ThrowingEventSender<Counter, ObservationFailure>>)>,
}

impl ScriptedStateSource {
    fn stream(&self) -> ThrowingEventStream<Counter, ObservationFailure> {
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        let current = {
            let mut state = self.state.lock().unwrap();
            state.1.push(sender.clone());
            state.0
        };
        let _ = sender.send(Counter { value: current });
        stream
    }

    fn set(&self, value: i64) {
        let senders = {
            let mut state = self.state.lock().unwrap();
            state.0 = value;
            state.1.clone()
        };
        for sender in senders {
            let _ = sender.send(Counter { value });
        }
    }
}

fn state_topic(
    name: &str,
    scope: ObservationTopicScope,
    on_start: impl Fn(&trail_daemon::observations::ObservationKey) + Send + Sync + 'static,
    source: Arc<ScriptedStateSource>,
) -> ObservationTopicDescriptor {
    let on_start = Arc::new(on_start);
    ObservationTopicDescriptor {
        name: name.to_owned(),
        topic_class: ObservationTopicClass::State,
        scope,
        make_feed: Arc::new(move |key, _client| {
            on_start(&key);
            let source = source.clone();
            Box::pin(async move {
                let feed = StateObservationFeed::new(move || {
                    let source = source.clone();
                    Box::pin(async move { Ok(source.stream()) })
                });
                Ok(Arc::new(feed) as Arc<dyn ObservationFeed>)
            })
        }),
    }
}

fn blob_topic(text: String) -> ObservationTopicDescriptor {
    ObservationTopicDescriptor {
        name: "blob".to_owned(),
        topic_class: ObservationTopicClass::State,
        scope: ObservationTopicScope::Global,
        make_feed: Arc::new(move |_key, _client| {
            let text = text.clone();
            Box::pin(async move {
                let feed = StateObservationFeed::new(move || {
                    let text = text.clone();
                    Box::pin(async move {
                        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
                        let _ = sender.send(Blob { text });
                        Ok(stream)
                    })
                });
                Ok(Arc::new(feed) as Arc<dyn ObservationFeed>)
            })
        }),
    }
}

fn canonical_resolver() -> DaemonObservationDeviceResolver {
    Arc::new(|selector: String| Box::pin(async move { DeviceId::parse(&selector) }))
}

struct Harness {
    hub: ObservationHub,
    alpha: Arc<ScriptedStateSource>,
    session: DaemonObservationChannelWireSession,
}

impl Harness {
    fn new(
        resolve_device: DaemonObservationDeviceResolver,
        maximum_server_message_bytes: usize,
        extra_topics: Vec<ObservationTopicDescriptor>,
    ) -> Self {
        Self::speaking(ProtocolVersion::CURRENT, resolve_device, maximum_server_message_bytes, extra_topics)
    }

    fn speaking(
        selected_version: ProtocolVersion,
        resolve_device: DaemonObservationDeviceResolver,
        maximum_server_message_bytes: usize,
        extra_topics: Vec<ObservationTopicDescriptor>,
    ) -> Self {
        let hub = ObservationHub::new(BOOT_ID, ContinuousRuntimeClock::shared());
        let alpha = Arc::new(ScriptedStateSource::default());
        let beta = Arc::new(ScriptedStateSource::default());
        beta.set(10);
        let mut topics = vec![
            state_topic("alpha", ObservationTopicScope::Global, |_| {}, alpha.clone()),
            state_topic("beta", ObservationTopicScope::Global, |_| {}, beta),
        ];
        topics.extend(extra_topics);
        let context = DaemonObservationChannelContext {
            hub: hub.clone(),
            registry: ObservationTopicRegistry::new(topics),
            daemon_boot_id: BOOT_ID.to_owned(),
        };
        let mut options = DaemonObservationChannelWireSessionOptions::new(
            context,
            selected_version,
            MAXIMUM_MESSAGE_BYTES,
            "test-connection".to_owned(),
            resolve_device,
            Logger::new(Area::Daemon, "observations"),
        );
        options.maximum_server_message_bytes = maximum_server_message_bytes;
        let session = DaemonObservationChannelWireSession::new(options).unwrap();
        Self { hub, alpha, session }
    }

    async fn started(
        resolve_device: DaemonObservationDeviceResolver,
        maximum_server_message_bytes: usize,
        extra_topics: Vec<ObservationTopicDescriptor>,
    ) -> Self {
        let harness = Self::new(resolve_device, maximum_server_message_bytes, extra_topics);
        harness.session.start();
        assert_eq!(harness.next().await["type"], "observe.welcome");
        harness
    }

    async fn plain() -> Self {
        Self::started(canonical_resolver(), DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES, Vec::new())
            .await
    }

    fn send(&self, text: &str) {
        self.session.receive_text(text);
    }

    async fn next_outbound(&self) -> Option<DaemonObservationChannelOutbound> {
        tokio::time::timeout(Duration::from_secs(5), self.session.outbox().next()).await.expect("no message in time")
    }

    async fn next(&self) -> Value {
        let message = self.next_outbound().await.expect("the connection ended");
        serde_json::from_str(&message.text).unwrap()
    }

    async fn close(self) {
        self.session.disconnect();
        self.hub.shutdown().await;
    }
}

fn counter(value: &Value) -> Option<i64> {
    value["value"].as_i64()
}

#[tokio::test]
async fn the_welcome_goes_first_and_lists_every_topic_with_its_class_scope_and_limits() {
    let harness =
        Harness::new(canonical_resolver(), DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES, Vec::new());
    harness.session.start();
    let welcome = harness.next().await;
    assert_eq!(welcome["type"], "observe.welcome");
    assert_eq!(welcome["daemonBootId"], BOOT_ID);
    let topics = welcome["topics"].as_array().unwrap();
    assert_eq!(topics.iter().map(|topic| topic["name"].as_str().unwrap()).collect::<Vec<_>>(), vec!["alpha", "beta"]);
    assert!(topics.iter().all(|topic| topic["class"] == "state" && topic["scope"] == "global"));
    assert!(topics.iter().all(|topic| topic.get("since").is_none()));
    assert_eq!(welcome["limits"]["maximumSubscriptions"], 1024);
    assert_eq!(welcome["limits"]["maximumMessageBytes"], MAXIMUM_MESSAGE_BYTES);
    assert_eq!(
        welcome["limits"]["maximumServerMessageBytes"],
        DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES
    );
    harness.close().await;
}

#[tokio::test]
async fn an_older_remote_connection_is_welcomed_in_its_own_version_and_its_hello_must_repeat_it() {
    let started = || async {
        let limit = DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES;
        let harness = Harness::speaking(ProtocolVersion::MINIMUM, canonical_resolver(), limit, Vec::new());
        harness.session.start();
        assert_eq!(harness.next().await["version"], serde_json::json!({"major": 0, "minor": 5}));
        harness
    };
    let harness = started().await;
    harness.send(r#"{"type":"observe.hello","version":{"major":0,"minor":5}}"#);
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    assert_eq!(harness.next().await["type"], "observe.pong");
    harness.close().await;

    let other = started().await;
    other.send(r#"{"type":"observe.hello","version":{"major":0,"minor":6}}"#);
    let failure = other.next_outbound().await.unwrap();
    assert!(failure.terminal);
    let failure: Value = serde_json::from_str(&failure.text).unwrap();
    assert_eq!(failure["error"]["code"], "protocol_mismatch");
    other.close().await;
}

#[tokio::test]
async fn several_subscriptions_share_one_connection_and_each_gets_its_own_values() {
    let harness = Harness::plain().await;
    harness.alpha.set(1);
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    harness.send(r#"{"type":"observe.subscribe","id":"s2","topic":"beta"}"#);
    let opened = [harness.next().await, harness.next().await];
    let by_id = |id: &str| opened.iter().find(|message| message["id"] == id).unwrap().clone();
    let first = by_id("s1");
    let second = by_id("s2");
    assert_eq!(first["type"], "observe.subscribed");
    assert_eq!(first["topic"], "alpha");
    assert_eq!(first["class"], "state");
    assert_eq!(counter(&first["value"]), Some(1));
    assert_eq!(counter(&second["value"]), Some(10));
    let opened_revision = first["revision"].as_u64().unwrap();
    harness.alpha.set(2);
    let state = harness.next().await;
    assert_eq!(state["type"], "observe.state");
    assert_eq!(state["id"], "s1");
    assert_eq!(counter(&state["value"]), Some(2));
    assert!(state["revision"].as_u64().unwrap() > opened_revision);
    assert!(state["observedAtMonotonicNanoseconds"].is_u64());
    harness.close().await;
}

#[tokio::test]
async fn one_connection_follows_many_open_apps_at_once() {
    let harness = Harness::plain().await;
    // Forty apps with five topics each.
    for index in 0..200 {
        harness.send(&format!(r#"{{"type":"observe.subscribe","id":"s{index}","topic":"alpha"}}"#));
    }
    for _ in 0..200 {
        assert_eq!(harness.next().await["type"], "observe.subscribed");
    }
    harness.close().await;
}

#[tokio::test]
async fn an_unknown_topic_ends_only_that_subscription_and_the_others_keep_flowing() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    assert_eq!(harness.next().await["type"], "observe.subscribed");
    harness.send(r#"{"type":"observe.subscribe","id":"s2","topic":"nope"}"#);
    let rejected = harness.next().await;
    assert_eq!(rejected["type"], "observe.unsubscribed");
    assert_eq!(rejected["id"], "s2");
    assert_eq!(rejected["reason"], "error");
    assert!(rejected["error"].is_object());
    harness.alpha.set(5);
    let state = harness.next().await;
    assert_eq!(state["type"], "observe.state");
    assert_eq!(state["id"], "s1");
    assert_eq!(counter(&state["value"]), Some(5));
    harness.close().await;
}

#[tokio::test]
async fn a_repeated_id_is_refused_with_a_non_fatal_error_and_the_live_subscription_goes_on() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    assert_eq!(harness.next().await["type"], "observe.subscribed");
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"beta"}"#);
    let refused = harness.next_outbound().await.unwrap();
    assert!(!refused.terminal);
    let rejected: Value = serde_json::from_str(&refused.text).unwrap();
    assert_eq!(rejected["type"], "observe.error");
    assert_eq!(rejected["id"], "s1");
    assert!(rejected.get("reason").is_none());
    assert!(rejected["error"].is_object());
    harness.alpha.set(7);
    let state = harness.next().await;
    assert_eq!(state["type"], "observe.state");
    assert_eq!(state["id"], "s1");
    assert_eq!(counter(&state["value"]), Some(7));
    harness.close().await;
}

#[tokio::test]
async fn unsubscribe_acknowledges_with_reason_client_and_nothing_more_arrives_for_that_id() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    assert_eq!(harness.next().await["type"], "observe.subscribed");
    harness.send(r#"{"type":"observe.unsubscribe","id":"s1"}"#);
    let closed = harness.next().await;
    assert_eq!(closed["type"], "observe.unsubscribed");
    assert_eq!(closed["id"], "s1");
    assert_eq!(closed["reason"], "client");
    assert!(closed.get("error").is_none());
    harness.alpha.set(9);
    harness.send(r#"{"type":"observe.ping","id":"after"}"#);
    let pong = harness.next().await;
    assert_eq!(pong["type"], "observe.pong");
    assert_eq!(pong["id"], "after");
    harness.close().await;
}

#[tokio::test]
async fn unsubscribing_an_unknown_id_is_refused_with_a_non_fatal_error_and_the_connection_goes_on() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.unsubscribe","id":"ghost"}"#);
    let refused = harness.next_outbound().await.unwrap();
    assert!(!refused.terminal);
    let error: Value = serde_json::from_str(&refused.text).unwrap();
    assert_eq!(error["type"], "observe.error");
    assert_eq!(error["id"], "ghost");
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    let pong = harness.next().await;
    assert_eq!(pong["type"], "observe.pong");
    assert_eq!(pong["id"], "p1");
    harness.close().await;
}

#[tokio::test]
async fn ping_is_answered_with_a_pong_carrying_the_same_id() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    let pong = harness.next().await;
    assert_eq!(pong, serde_json::json!({"type": "observe.pong", "id": "p1"}));
    harness.close().await;
}

#[tokio::test]
async fn a_binary_frame_is_a_fatal_protocol_error_that_closes_the_connection() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    assert_eq!(harness.next().await["type"], "observe.subscribed");
    harness.session.receive_binary();
    let terminal = harness.next_outbound().await.unwrap();
    assert!(terminal.terminal);
    let error: Value = serde_json::from_str(&terminal.text).unwrap();
    assert_eq!(error["type"], "observe.error");
    assert!(error.get("id").is_none());
    assert!(error["error"].is_object());
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    harness.session.disconnect();
    assert!(harness.next_outbound().await.is_none());
    harness.hub.shutdown().await;
}

#[tokio::test]
async fn a_hello_after_the_first_message_is_a_fatal_protocol_error() {
    let harness = Harness::plain().await;
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    assert_eq!(harness.next().await["type"], "observe.pong");
    harness.send(r#"{"type":"observe.hello","version":{"major":0,"minor":1}}"#);
    let failure = harness.next_outbound().await.unwrap();
    assert!(failure.terminal);
    assert_eq!(serde_json::from_str::<Value>(&failure.text).unwrap()["type"], "observe.error");
    harness.close().await;
}

#[tokio::test]
async fn resuming_at_the_current_epoch_and_revision_answers_unchanged_without_the_value() {
    let harness = Harness::plain().await;
    harness.alpha.set(3);
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"alpha"}"#);
    let opened = harness.next().await;
    let epoch = opened["epoch"].as_str().unwrap().to_owned();
    let revision = opened["revision"].as_u64().unwrap();
    harness.send(&format!(
        r#"{{"type":"observe.subscribe","id":"s2","topic":"alpha","resume":{{"epoch":"{epoch}","revision":{revision}}}}}"#
    ));
    let resumed = harness.next().await;
    assert_eq!(resumed["type"], "observe.subscribed");
    assert_eq!(resumed["id"], "s2");
    assert_eq!(resumed["unchanged"], true);
    assert_eq!(resumed["epoch"], epoch.as_str());
    assert_eq!(resumed["revision"], revision);
    assert!(resumed.get("value").is_none());
    harness.close().await;
}

#[tokio::test]
async fn device_selectors_resolve_before_the_key_so_two_spellings_share_one_observation() {
    let canonical = DeviceId::parse("ios-simulator:7639d677-0000-4000-8000-000000000001").unwrap();
    let starts = Arc::new(AtomicUsize::new(0));
    let gamma = Arc::new(ScriptedStateSource::default());
    gamma.set(4);
    let resolved = canonical.clone();
    let resolver: DaemonObservationDeviceResolver = Arc::new(move |selector: String| {
        let resolved = resolved.clone();
        Box::pin(async move {
            match selector.as_str() {
                "@started" | "iPhone 17 Pro" => Ok(resolved),
                other if other == resolved.as_str() => Ok(resolved),
                _ => Err(TrailError::new(TrailErrorCode::DeviceNotFound, "No device matches the selector.")),
            }
        })
    });
    let expected = canonical.clone();
    let counted = starts.clone();
    let topic = state_topic(
        "gamma",
        ObservationTopicScope::Device,
        move |key| {
            assert_eq!(key.device_id.as_ref(), Some(&expected));
            counted.fetch_add(1, Ordering::SeqCst);
        },
        gamma,
    );
    let harness =
        Harness::started(resolver, DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES, vec![topic]).await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"gamma","deviceId":"@started"}"#);
    let first = harness.next().await;
    assert_eq!(first["type"], "observe.subscribed");
    assert_eq!(first["id"], "s1");
    assert_eq!(counter(&first["value"]), Some(4));
    harness.send(r#"{"type":"observe.subscribe","id":"s2","topic":"gamma","deviceId":"iPhone 17 Pro"}"#);
    let second = harness.next().await;
    assert_eq!(second["type"], "observe.subscribed");
    assert_eq!(second["id"], "s2");
    assert_eq!(second["epoch"], first["epoch"]);
    let inventory = harness.hub.inventory();
    assert_eq!(inventory.len(), 1);
    assert_eq!(inventory[0].key.device_id.as_ref(), Some(&canonical));
    assert_eq!(inventory[0].subscribers, 2);
    assert_eq!(starts.load(Ordering::SeqCst), 1);
    harness.send(r#"{"type":"observe.subscribe","id":"s3","topic":"gamma","deviceId":"ghost"}"#);
    let rejected = harness.next().await;
    assert_eq!(rejected["type"], "observe.unsubscribed");
    assert_eq!(rejected["id"], "s3");
    assert_eq!(rejected["reason"], "error");
    assert_eq!(rejected["error"]["code"], "device_not_found");
    assert_eq!(harness.hub.inventory()[0].subscribers, 2);
    harness.close().await;
}

#[tokio::test]
async fn a_state_value_above_the_clients_inbound_limit_still_goes_out_whole() {
    let large = "x".repeat(2 * MAXIMUM_MESSAGE_BYTES);
    let harness = Harness::started(
        canonical_resolver(),
        DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES,
        vec![blob_topic(large.clone())],
    )
    .await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"blob"}"#);
    let opened = harness.next().await;
    assert_eq!(opened["type"], "observe.subscribed");
    assert_eq!(opened["value"]["text"].as_str(), Some(large.as_str()));
    harness.close().await;
}

#[tokio::test]
async fn a_state_value_above_the_outbound_limit_ends_only_that_subscription() {
    let harness = Harness::started(canonical_resolver(), 64 * 1_024, vec![blob_topic("x".repeat(128 * 1_024))]).await;
    harness.send(r#"{"type":"observe.subscribe","id":"s1","topic":"blob"}"#);
    let ended = harness.next().await;
    assert_eq!(ended["type"], "observe.unsubscribed");
    assert_eq!(ended["id"], "s1");
    assert_eq!(ended["reason"], "error");
    harness.send(r#"{"type":"observe.ping","id":"p1"}"#);
    assert_eq!(harness.next().await["type"], "observe.pong");
    harness.close().await;
}
