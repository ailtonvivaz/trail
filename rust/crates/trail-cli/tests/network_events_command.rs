//! `trail network events`.

#[macro_use]
mod support;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::StreamExt as _;
use support::{Harness, locked, run};
use trail_cli::environment::{CommandNetworkEventStream, DaemonEnvironment, StreamClose};
use trail_client::TrailClientResult;
use trail_client_models::{NetworkEvent, NetworkEventStreamCloseReason, NetworkEventStreamEvent, NetworkEventStreamOpened};

#[derive(Default)]
struct Fake {
    harness: Harness,
    calls: Arc<Mutex<Vec<String>>>,
    events: Vec<NetworkEventStreamEvent>,
    /// Whether the events end after the last one; otherwise the stream stays open.
    ends: bool,
}

struct Closer(Arc<Mutex<Vec<String>>>);

#[async_trait]
impl StreamClose for Closer {
    async fn close(&self) -> TrailClientResult<()> {
        locked(&self.0).push("close".to_owned());
        Ok(())
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn open_network_events(
        &self,
        device_id: &str,
        traffic_id: &str,
    ) -> TrailClientResult<CommandNetworkEventStream> {
        locked(&self.calls).push(format!("open:{device_id}:{traffic_id}"));
        let events = futures_util::stream::iter(self.events.clone().into_iter().map(Ok));
        let events = if self.ends {
            events.boxed()
        } else {
            events.chain(futures_util::stream::pending()).boxed()
        };
        Ok(CommandNetworkEventStream {
            opened: NetworkEventStreamOpened {
                stream_id: "network-stream".to_owned(),
                device_id: device_id.to_owned(),
                session_id: "network-session".to_owned(),
                generation: 1,
                traffic_id: traffic_id.to_owned(),
            },
            events,
            closer: Box::new(Closer(self.calls.clone())),
        })
    }
}

#[tokio::test]
async fn events_give_the_explicit_device_precedence_and_emit_camel_case_ndjson() {
    let headers = BTreeMap::from([("accept".to_owned(), vec!["application/json".to_owned()])]);
    let event = NetworkEvent::request(
        "flow-01",
        "2026-08-02T12:00:00Z",
        None,
        "GET",
        "https://example.test/api",
        headers,
        None,
    )
    .unwrap();
    let fake = Fake {
        harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment"),
        events: vec![
            NetworkEventStreamEvent::Event { sequence: 2, network_event: Box::new(event) },
            NetworkEventStreamEvent::Dropped { sequence: 3, count: 4 },
            NetworkEventStreamEvent::Closed { sequence: 4, reason: NetworkEventStreamCloseReason::TrafficStopped },
        ],
        ends: true,
        ..Fake::default()
    };
    let arguments = ["network", "events", "--device", "ios:explicit", "--traffic", "traffic-01", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());

    assert_eq!(*locked(&fake.calls), ["open:ios:explicit:traffic-01", "close"]);
    let lines: Vec<serde_json::Value> =
        fake.harness.output().lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(lines.len(), 4);
    assert_eq!(lines[0]["type"], "network.events.opened");
    assert_eq!(lines[0]["data"]["deviceId"], "ios:explicit");
    assert_eq!(lines[0]["data"]["trafficId"], "traffic-01");
    assert_eq!(lines[0]["data"]["streamId"], "network-stream");
    assert_eq!(lines[1]["type"], "network.events.event");
    assert_eq!(lines[1]["sequence"], 2);
    assert_eq!(lines[1]["data"]["flowId"], "flow-01");
    assert_eq!(lines[1]["data"]["observedAt"], "2026-08-02T12:00:00Z");
    assert_eq!(lines[2]["type"], "network.events.dropped");
    assert_eq!(lines[2]["data"]["count"], 4);
    assert_eq!(lines[3]["type"], "network.events.closed");
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn an_interrupt_closes_the_live_stream_exactly_once() {
    let interrupt = Arc::new(tokio::sync::Notify::new());
    interrupt.notify_one();
    let mut harness = Harness::new();
    harness.client_instance_id = Mutex::new(None);
    harness.interrupt = Some(interrupt);
    let fake = Fake { harness, ..Fake::default() };
    let arguments = ["network", "events", "--traffic", "traffic-interrupt"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());

    assert_eq!(*locked(&fake.calls), ["open:@started:traffic-interrupt", "close"]);
    let output = fake.harness.output();
    assert!(output.contains("Network events opened for @started"), "{output}");
    assert_eq!(fake.harness.errors(), "");
}
