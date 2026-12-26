//! Channel, streams and writer.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use uuid::Uuid;

use super::fixtures::*;
use super::serialized::{self, Value};
use crate::native::{XpcDictionary, XpcObject, XpcTestListener};
use crate::*;

#[derive(Default)]
struct Recorded {
    log: Vec<String>,
    acknowledgements: Vec<bool>,
    handler: Option<IosCoreDeviceStreamHandler>,
    stream_request: Option<XpcObject>,
    requests: usize,
    cancelled: bool,
    invalidated: bool,
}

/// Scripted channel: records sends and barrier requests, captures a stream's handler so the test
/// delivers its events, and records the acknowledgement of every push.
struct FakeChannel {
    state: Mutex<Recorded>,
    fail_requests_after: Option<usize>,
    reply: XpcObject,
}

impl FakeChannel {
    fn scripted(fail_requests_after: Option<usize>, reply: XpcObject) -> Arc<Self> {
        Arc::new(Self { state: Mutex::default(), fail_requests_after, reply })
    }

    fn new() -> Arc<Self> {
        Self::scripted(None, dictionary([]))
    }

    fn log(&self) -> Vec<String> {
        self.state.lock().unwrap().log.clone()
    }

    fn acknowledgements(&self) -> Vec<bool> {
        self.state.lock().unwrap().acknowledgements.clone()
    }

    fn cancelled(&self) -> bool {
        self.state.lock().unwrap().cancelled
    }

    fn stream_request(&self) -> XpcObject {
        self.state.lock().unwrap().stream_request.clone().expect("a stream request")
    }

    fn invalidate(&self) {
        self.state.lock().unwrap().invalidated = true;
    }

    fn deliver(&self, event: IosCoreDeviceStreamEvent) {
        let handler = self.state.lock().unwrap().handler.clone();
        if let Some(handler) = handler {
            handler(event);
        }
    }
}

#[async_trait]
impl IosCoreDeviceChannel for FakeChannel {
    async fn request(&self, message: XpcObject, _timeout: Duration) -> TrailResult<XpcObject> {
        let mut state = self.state.lock().unwrap();
        state.requests += 1;
        if message.get("isBarrier").and_then(|value| value.as_bool()) == Some(true) {
            state.log.push("request:barrier".into());
        }
        if self.fail_requests_after.is_some_and(|limit| state.requests > limit) {
            return Err(TrailError::new(TrailErrorCode::Timeout, "no reply").retryable(true));
        }
        Ok(self.reply.clone())
    }

    fn send(&self, message: &XpcObject) -> TrailResult<()> {
        let source = message
            .get("payload")
            .and_then(|payload| payload.get("data"))
            .and_then(|data| serialized::decode(&data.as_data()?))
            .and_then(|fields| match fields.get("source") {
                Some(Value::Text(source)) => Some(source.clone()),
                _ => None,
            });
        self.state.lock().unwrap().log.push(format!("send:{}", source.unwrap_or_else(|| "?".into())));
        Ok(())
    }

    fn stream(&self, message: &XpcObject, events: IosCoreDeviceStreamHandler) {
        let mut state = self.state.lock().unwrap();
        state.handler = Some(events);
        state.stream_request = Some(message.clone());
    }

    fn reply(&self, _message: &XpcObject, fill: &mut dyn FnMut(&mut XpcDictionary)) {
        let mut reply = XpcDictionary::new();
        fill(&mut reply);
        let cancel = reply.build().get(IosCoreDeviceWire::CANCELLATION_KEY).and_then(|value| value.as_bool());
        self.state.lock().unwrap().acknowledgements.push(cancel.unwrap_or(false));
    }

    fn is_invalidated(&self) -> bool {
        self.state.lock().unwrap().invalidated
    }

    fn cancel(&self) {
        let mut state = self.state.lock().unwrap();
        state.cancelled = true;
        state.invalidated = true;
    }
}

fn connect(channels: Vec<Arc<FakeChannel>>) -> IosVirtualMachineControlConnect {
    let channels = Mutex::new(VecDeque::from(channels));
    Arc::new(move || {
        let channel: Arc<dyn IosCoreDeviceChannel> = channels.lock().unwrap().pop_front().expect("another channel");
        Ok(channel)
    })
}

fn no_tail() -> IosVirtualMachineControlTiming {
    IosVirtualMachineControlTiming { activation_tail: Duration::ZERO, ..Default::default() }
}

fn hinge(degrees: f64) -> IosVirtualMachineControl {
    IosVirtualMachineControl::Hinge { degrees }
}

#[tokio::test]
async fn the_writer_activates_once_then_sends_each_report_followed_by_a_barrier() {
    let channel = FakeChannel::new();
    // A second connection would panic.
    let writer = IosVirtualMachineControlWriter::new(no_tail(), connect(vec![channel.clone()]));

    writer.apply(hinge(130.0)).await.unwrap();
    writer.apply(IosVirtualMachineControl::Orientation(IosVirtualMachineOrientation::LandscapeLeft)).await.unwrap();

    assert_eq!(
        channel.log(),
        [
            "request:barrier",
            "send:hinge-slider-control",
            "request:barrier",
            "send:orientation-picker-control",
            "request:barrier"
        ]
    );
}

#[tokio::test]
async fn an_unconfirmed_report_drops_the_connection_and_the_next_one_reconnects() {
    let first = FakeChannel::scripted(Some(1), dictionary([]));
    let second = FakeChannel::new();
    let writer = IosVirtualMachineControlWriter::new(no_tail(), connect(vec![first.clone(), second.clone()]));

    assert!(writer.apply(hinge(10.0)).await.is_err());
    assert!(first.cancelled());
    writer.apply(hinge(20.0)).await.unwrap();
    assert_eq!(second.log(), ["request:barrier", "send:hinge-slider-control", "request:barrier"]);
}

fn client_over(channels: Vec<Arc<FakeChannel>>, timing: IosCoreDeviceClientTiming) -> IosCoreDeviceClient {
    let mut queue = VecDeque::from(channels);
    let last = queue.back().cloned().expect("a channel");
    let queue = Mutex::new(std::mem::take(&mut queue));
    IosCoreDeviceClient::new(
        "UDID",
        Some(two_panel_map()),
        timing,
        Arc::new(|| IosCoreDeviceVersion::parse("1.2")),
        Arc::new(move |_| {
            let channel: Arc<dyn IosCoreDeviceChannel> =
                queue.lock().unwrap().pop_front().unwrap_or_else(|| last.clone());
            Ok(channel)
        }),
    )
}

fn client(channel: &Arc<FakeChannel>) -> IosCoreDeviceClient {
    client_over(vec![channel.clone()], IosCoreDeviceClientTiming::default())
}

fn side_channel(request: XpcObject) -> Uuid {
    let proxy = request.get("CoreDevice.input").unwrap().get("streamProxy").unwrap();
    Uuid::from_bytes(proxy.get("sideChannel").unwrap().as_uuid().unwrap())
}

fn display_output(active: &str) -> XpcObject {
    let displays = ["LCD", "LCD-1"].map(|name| {
        dictionary([
            ("uniqueId", text(name)),
            ("name", text(name)),
            ("primary", boolean(name == "LCD")),
            ("pointScale", int(3)),
            ("currentOrientation", text("rot0")),
            ("type", dictionary([("integrated", dictionary([]))])),
            ("bounds", rect(0.0, 0.0, 100.0, 200.0)),
            ("active", boolean(name == active)),
            ("backlightState", text("activeOn")),
        ])
    });
    dictionary([("current", boolean(true)), ("displays", array(displays))])
}

#[tokio::test]
async fn a_stream_yields_pushes_acknowledges_each_and_ends_on_the_final_reply() {
    let channel = FakeChannel::new();
    let client = client(&channel);
    let mut stream = client.display_reports();
    let request = channel.stream_request();
    assert_eq!(
        request.get("CoreDevice.actionIdentifier").unwrap().as_string().unwrap(),
        "com.apple.coredevice.action.displayinfoupdates"
    );

    let push = pushed(side_channel(request), vec![display_output("LCD"), display_output("LCD-1")]);
    channel.deliver(IosCoreDeviceStreamEvent::Pushed(push));
    channel.deliver(IosCoreDeviceStreamEvent::FinalReply(dictionary([])));

    let mut active = Vec::new();
    while let Some(report) = stream.next().await.unwrap() {
        active.extend(
            report.integrated().filter(|display| display.is_active == Some(true)).map(|display| display.name.clone()),
        );
    }
    assert_eq!(active, ["LCD", "LCD-1"]);
    assert_eq!(channel.acknowledgements(), [false]);
    assert!(channel.cancelled());
}

#[tokio::test]
async fn a_lost_connection_or_an_unreadable_push_ends_the_stream_with_an_error() {
    let lost = FakeChannel::new();
    let mut stream = client(&lost).hinge_angles();
    lost.deliver(IosCoreDeviceStreamEvent::ConnectionLost { interrupted: true });
    assert!(stream.next().await.is_err());

    let garbled = FakeChannel::new();
    let mut stream = client(&garbled).hinge_angles();
    garbled.deliver(IosCoreDeviceStreamEvent::Pushed(pushed(Uuid::new_v4(), Vec::new())));
    assert!(stream.next().await.is_err());
    assert!(garbled.acknowledgements().is_empty());
}

#[tokio::test]
async fn a_stream_with_no_first_push_in_time_times_out() {
    let channel = FakeChannel::new();
    let timing = IosCoreDeviceClientTiming { first_push_timeout: Duration::from_millis(50), ..Default::default() };
    let mut stream = client_over(vec![channel], timing).display_reports();
    assert_eq!(stream.next().await.unwrap_err().code, TrailErrorCode::Timeout);
}

#[tokio::test]
async fn a_read_reuses_its_connection_and_reconnects_after_invalidation() {
    let reply = |active| dictionary([("CoreDevice.output", display_output(active))]);
    let first = FakeChannel::scripted(None, reply("LCD"));
    let replacement = FakeChannel::scripted(None, reply("LCD-1"));
    let client = client_over(vec![first.clone(), replacement.clone()], IosCoreDeviceClientTiming::default());

    client.display_report().await.unwrap();
    let warm = client.display_report().await.unwrap();
    assert_eq!(warm.display(1).unwrap().is_active, Some(true));
    first.invalidate();
    let fresh = client.display_report().await.unwrap();
    assert_eq!(fresh.display(3).unwrap().is_active, Some(true));
    client.close();
    assert!(replacement.cancelled());
}

/// The real XPC channel against an in-process anonymous listener standing in for the guest.
#[tokio::test]
async fn the_xpc_connection_routes_replies_pushes_and_acknowledgements() {
    let provider = XpcTestListener::new(IosCoreDeviceWire::CANCELLATION_KEY);
    let connection = Arc::new(IosCoreDeviceXpcConnection::new(provider.connect(), "test"));

    let reply = connection.request(dictionary([("read", boolean(true))]), Duration::from_secs(2)).await.unwrap();
    assert_eq!(reply.get("answered").unwrap().as_bool(), Some(true));

    let (events, mut seen) = tokio::sync::mpsc::unbounded_channel();
    let answering = Arc::downgrade(&connection);
    connection.stream(
        &dictionary([("stream", boolean(true))]),
        Arc::new(move |event| match event {
            IosCoreDeviceStreamEvent::Pushed(message) => {
                let number = message.get("n").unwrap().as_int64().unwrap();
                let _ = events.send(format!("push:{number}"));
                if let Some(connection) = answering.upgrade() {
                    connection.reply(&message, &mut |reply| {
                        reply.set(IosCoreDeviceWire::CANCELLATION_KEY, boolean(false));
                    });
                }
            }
            IosCoreDeviceStreamEvent::FinalReply(_) => {
                let _ = events.send("final".to_owned());
            }
            IosCoreDeviceStreamEvent::ConnectionLost { .. } => {
                let _ = events.send("lost".to_owned());
            }
        }),
    );
    let mut received = Vec::new();
    while received.len() < 3 {
        let event = tokio::time::timeout(Duration::from_secs(5), seen.recv()).await.unwrap().unwrap();
        received.push(event);
    }
    assert_eq!(received, ["push:1", "push:2", "final"]);
    assert_eq!(provider.acknowledgements(), [false, false]);
    connection.cancel();
}
