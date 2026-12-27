//! Screen touches for the live mirrors: the path each physical action draws, the hub that hands
//! touches to every stream but the sender's, and the input of one lease reaching the other
//! owners' open streams.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::{DeviceNamespace, EventStream};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, InputAction, InputActionRequest,
    InputCompletionPolicy, InputDuration, InputKey, InputResolution, InputResolutionMethod, InteractivePointerContact,
    InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PerceptionRole, PerformedTouch,
    PhysicalInputAction, PlatformActionResult, PlatformElementInputAction, PlatformInputAction, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, ScreenTouchAuthor, ScreenTouchEvent, ScreenTouchGesture,
    ScreenTouchGesturePoint, ScreenTouchHub, ScreenTouchKind, ScreenTouchPointer, ScreenTouchSubscription,
    ScreenVideoDriver, SessionClientKind, SessionOwnerRequest,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamEvent, ScreenStreamTerminal};

use crate::output::helpers::{geometry, png_header, point, rect, request};
use crate::output::support::{device_id, runtime_with, started_device};

const APPLICATION_ID: &str = "com.example.app";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn tap_event(id: &str) -> ScreenTouchEvent {
    ScreenTouchEvent::Gesture(ScreenTouchGesture {
        touch_id: id.to_owned(),
        kind: ScreenTouchKind::Tap,
        driver: ScreenVideoDriver::Agent,
        points: vec![ScreenTouchGesturePoint { x: 0.5, y: 0.5, ms: 0 }],
        duration_milliseconds: 0,
        author: None,
    })
}

async fn drain_subscription(mut touches: ScreenTouchSubscription) -> Vec<ScreenTouchEvent> {
    let mut received = Vec::new();
    while let Some(event) = touches.next().await {
        received.push(event);
    }
    received
}

async fn drain(mut touches: EventStream<ScreenTouchEvent>) -> Vec<ScreenTouchEvent> {
    let mut received = Vec::new();
    while let Some(event) = touches.next().await {
        received.push(event);
    }
    received
}

fn action_id(suffix: u64) -> String {
    format!("00000000-0000-0000-0000-{suffix:012}")
}

fn owner(suffix: &str, name: Option<&str>) -> SessionOwnerRequest {
    SessionOwnerRequest::new(
        SessionClientKind::Test,
        format!("touch-{suffix}"),
        "touch.test",
        format!("touch-{suffix}"),
        name,
    )
    .unwrap()
}

fn gesture_point(x: f64, y: f64, ms: u64) -> ScreenTouchGesturePoint {
    ScreenTouchGesturePoint { x, y, ms }
}

/// A stream that sends no media and ends when cancelled.
#[derive(Default)]
struct IdleScreenStreamSubscription {
    cancelled: Mutex<bool>,
    changed: Notify,
}

#[async_trait]
impl PlatformScreenStreamSubscription for IdleScreenStreamSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        loop {
            let changed = self.changed.notified();
            if *lock(&self.cancelled) {
                return Ok(None);
            }
            changed.await;
        }
    }

    fn request_keyframe(&self) {}

    fn cancel(&self) {
        *lock(&self.cancelled) = true;
        self.changed.notify_waiters();
    }
}

struct Fixture {
    device: DeviceDescriptor,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture() -> Fixture {
    let device = started_device(&device_id("touch-device"), "boot-touch");
    let geometry = geometry();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut field = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::TextField,
        "TextField",
        rect(10.0, 20.0, 80.0, 44.0),
        true,
    );
    field.accessibility_identifier = Some("field".to_owned());
    let perception = PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, field]);
    let screenshot = PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap();
    let mut output =
        FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION_ID.to_owned(), perception)]));
    output.screen_stream_subscription = Some(Arc::new(IdleScreenStreamSubscription::default()));
    // As a platform does: an element action reports the touch it made at the element (typing, the
    // focus tap); a physical one its own touch; keys none.
    let input = FakeInputFixture::with_operation(move |action| {
        let element = point(0.5, 0.5);
        let touches = match action {
            PlatformInputAction::Physical(physical) => PerformedTouch::from_action(physical, 0).into_iter().collect(),
            PlatformInputAction::Element(PlatformElementInputAction::Tap { .. }) => {
                vec![PerformedTouch::tap(element, 0)]
            }
            PlatformInputAction::Element(PlatformElementInputAction::DoubleTap { .. }) => {
                vec![PerformedTouch::double_tap(element, 0)]
            }
            PlatformInputAction::Element(PlatformElementInputAction::LongPress { duration, .. }) => {
                vec![PerformedTouch::long_press(element, duration.milliseconds, 0)]
            }
            PlatformInputAction::Element(
                PlatformElementInputAction::Type { .. } | PlatformElementInputAction::Fill { .. },
            ) => vec![PerformedTouch::tap(element, 0)],
        };
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        resolution.point = Some(element);
        resolution.geometry = Some(geometry);
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches,
        })
    });
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        Some(input),
        None,
    ));
    Fixture { device, runtime: runtime_with(vec![adapter], 0).unwrap().runtime }
}

fn field_query() -> ElementQuery {
    ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("field".to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap()
}

fn dispatched(suffix: u64, action: InputAction) -> InputActionRequest {
    request(action_id(suffix), action, InputCompletionPolicy::dispatch())
}

#[test]
fn each_physical_action_with_a_point_makes_its_touch_and_the_rest_make_none() {
    let a = point(0.2, 0.8);
    let b = point(0.6, 0.1);
    let path = |action: PhysicalInputAction| {
        PerformedTouch::from_action(&action, 0).map(|touch| {
            let points: Vec<(f64, f64, u64)> = touch.points.iter().map(|p| (p.x, p.y, p.ms)).collect();
            (touch.kind, points, touch.duration_milliseconds)
        })
    };
    assert_eq!(path(PhysicalInputAction::Tap { point: a }), Some((ScreenTouchKind::Tap, vec![(0.2, 0.8, 0)], 0)));
    assert_eq!(
        path(PhysicalInputAction::DoubleTap { point: a }).map(|touch| touch.0),
        Some(ScreenTouchKind::DoubleTap)
    );
    assert_eq!(
        path(PhysicalInputAction::LongPress { point: a, duration: InputDuration::new(600).unwrap() }),
        Some((ScreenTouchKind::LongPress, vec![(0.2, 0.8, 0), (0.2, 0.8, 600)], 600))
    );
    assert_eq!(
        path(PhysicalInputAction::Swipe { from: a, to: b, duration: InputDuration::new(300).unwrap() }),
        Some((ScreenTouchKind::Swipe, vec![(0.2, 0.8, 0), (0.6, 0.1, 300)], 300))
    );
    assert_eq!(
        path(PhysicalInputAction::Drag {
            from: a,
            to: b,
            hold_duration: InputDuration::new(200).unwrap(),
            move_duration: InputDuration::new(400).unwrap(),
        }),
        Some((ScreenTouchKind::Drag, vec![(0.2, 0.8, 0), (0.2, 0.8, 200), (0.6, 0.1, 600)], 600))
    );
    assert_eq!(path(PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: Default::default() }), None);
    assert_eq!(path(PhysicalInputAction::Home), None);
    assert_eq!(path(PhysicalInputAction::TypeFocused { text: "a".to_owned() }), None);
}

#[tokio::test]
async fn the_hub_skips_the_senders_streams_and_reaches_every_other_one() {
    let hub = ScreenTouchHub::new();
    let senders = hub.subscribe("s1", "sender");
    let others = hub.subscribe("s2", "other");
    let event = tap_event("t1");
    hub.publish(&event, "sender");
    hub.unsubscribe("s1");
    hub.unsubscribe("s2");
    assert!(drain_subscription(senders).await.is_empty());
    assert_eq!(drain_subscription(others).await, [event]);
}

#[tokio::test]
async fn a_lagging_stream_keeps_only_the_newest_touches_and_never_blocks_the_publisher() {
    let hub = ScreenTouchHub::new();
    let touches = hub.subscribe("s1", "reader");
    let total = ScreenTouchHub::CAPACITY + 5;
    for index in 0..total {
        hub.publish(&tap_event(&format!("t{index}")), "agent");
    }
    hub.unsubscribe("s1");
    let received = drain_subscription(touches).await;
    assert_eq!(received.len(), ScreenTouchHub::CAPACITY);
    assert_eq!(received.first(), Some(&tap_event("t5")));
    assert_eq!(received.last(), Some(&tap_event(&format!("t{}", total - 1))));
}

#[tokio::test]
async fn an_agents_input_reaches_another_owners_open_stream_physical_element_and_the_focus_tap_of_typing() {
    let fixture = fixture();
    let mirror = fixture.runtime.open_session(&fixture.device.device_id, &owner("mirror", None)).await.unwrap();
    let agent =
        fixture.runtime.open_session(&fixture.device.device_id, &owner("agent", Some("Example Agent"))).await.unwrap();
    // Every touch names the client whose lease dispatched it.
    let author = ScreenTouchAuthor {
        kind: SessionClientKind::Test,
        instance_id: "touch-agent".to_owned(),
        name: Some("Example Agent".to_owned()),
    };
    let stream = mirror.access().open_screen_stream().await.unwrap();
    let own = agent.access().open_screen_stream().await.unwrap();
    let application = || ApplicationTarget::identifier(APPLICATION_ID).unwrap();

    let swipe = PhysicalInputAction::Swipe {
        from: point(0.25, 0.75),
        to: point(0.75, 0.25),
        duration: InputDuration::new(300).unwrap(),
    };
    agent.access().perform_input(dispatched(1, InputAction::Physical(swipe))).await.unwrap();
    let key = PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: Default::default() };
    agent.access().perform_input(dispatched(2, InputAction::Physical(key))).await.unwrap();
    let press = ElementInputAction::LongPress {
        application: application(),
        query: field_query(),
        duration: InputDuration::new(650).unwrap(),
    };
    agent.access().perform_input(dispatched(3, InputAction::Element(Box::new(press)))).await.unwrap();
    // Typing into a field taps it first: that finger shows too.
    let typing = ElementInputAction::Type { application: application(), query: field_query(), text: "abc".to_owned() };
    agent.access().perform_input(dispatched(4, InputAction::Element(Box::new(typing)))).await.unwrap();

    stream.close().await;
    own.close().await;
    let gesture = |suffix: u64, kind, points, duration_milliseconds| {
        ScreenTouchEvent::Gesture(ScreenTouchGesture {
            touch_id: action_id(suffix),
            kind,
            driver: ScreenVideoDriver::Agent,
            points,
            duration_milliseconds,
            author: Some(author.clone()),
        })
    };
    assert_eq!(
        drain(stream.take_touches().unwrap()).await,
        [
            gesture(1, ScreenTouchKind::Swipe, vec![gesture_point(0.25, 0.75, 0), gesture_point(0.75, 0.25, 300)], 300),
            gesture(3, ScreenTouchKind::LongPress, vec![gesture_point(0.5, 0.5, 0), gesture_point(0.5, 0.5, 650)], 650),
            gesture(4, ScreenTouchKind::Tap, vec![gesture_point(0.5, 0.5, 0)], 0),
        ]
    );
    assert!(drain(own.take_touches().unwrap()).await.is_empty());

    agent.close();
    mirror.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_mirrors_live_pointer_reaches_the_other_mirrors_phase_by_phase() {
    let fixture = fixture();
    let sender = fixture.runtime.open_session(&fixture.device.device_id, &owner("sender", None)).await.unwrap();
    let watcher = fixture.runtime.open_session(&fixture.device.device_id, &owner("watcher", None)).await.unwrap();
    let watching = watcher.access().open_screen_stream().await.unwrap();
    let sending = sender.access().open_screen_stream().await.unwrap();

    let at = point(0.3, 0.3);
    let phases = [InteractivePointerPhase::Began, InteractivePointerPhase::Moved, InteractivePointerPhase::Ended];
    for (sequence, phase) in (1..).zip(phases) {
        let event = InteractivePointerEvent::together("g1", sequence, phase, &[at]).unwrap();
        sender.access().perform_interactive_pointer(event).await.unwrap();
    }

    watching.close().await;
    sending.close().await;
    let author =
        ScreenTouchAuthor { kind: SessionClientKind::Test, instance_id: "touch-sender".to_owned(), name: None };
    let expected: Vec<ScreenTouchEvent> = phases
        .into_iter()
        .map(|phase| {
            ScreenTouchEvent::Pointer(ScreenTouchPointer {
                gesture_id: "g1".to_owned(),
                contacts: vec![InteractivePointerContact::new(0, phase, at).unwrap()],
                driver: ScreenVideoDriver::Agent,
                author: Some(author.clone()),
            })
        })
        .collect();
    assert_eq!(drain(watching.take_touches().unwrap()).await, expected);
    assert!(drain(sending.take_touches().unwrap()).await.is_empty());

    sender.close();
    watcher.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_multi_finger_pointer_reaches_the_other_mirrors_as_one_frame_with_every_finger() {
    let fixture = fixture();
    let sender = fixture.runtime.open_session(&fixture.device.device_id, &owner("sender", None)).await.unwrap();
    let watcher = fixture.runtime.open_session(&fixture.device.device_id, &owner("watcher", None)).await.unwrap();
    let watching = watcher.access().open_screen_stream().await.unwrap();
    let sending = sender.access().open_screen_stream().await.unwrap();

    let left = point(0.3, 0.3);
    let right = point(0.7, 0.3);
    let right_moved = point(0.7, 0.5);
    let contact = |id, phase, at| InteractivePointerContact::new(id, phase, at).unwrap();
    // Two fingers down, then the left one lifts while the right one keeps moving.
    let frames = vec![
        vec![contact(0, InteractivePointerPhase::Began, left), contact(1, InteractivePointerPhase::Began, right)],
        vec![contact(0, InteractivePointerPhase::Ended, left), contact(1, InteractivePointerPhase::Moved, right_moved)],
        vec![contact(1, InteractivePointerPhase::Ended, right_moved)],
    ];
    for (sequence, contacts) in (1..).zip(frames.clone()) {
        let event = InteractivePointerEvent::new("g2", sequence, contacts).unwrap();
        sender.access().perform_interactive_pointer(event).await.unwrap();
    }

    watching.close().await;
    sending.close().await;
    let author =
        ScreenTouchAuthor { kind: SessionClientKind::Test, instance_id: "touch-sender".to_owned(), name: None };
    let expected: Vec<ScreenTouchEvent> = frames
        .into_iter()
        .map(|contacts| {
            ScreenTouchEvent::Pointer(ScreenTouchPointer {
                gesture_id: "g2".to_owned(),
                contacts,
                driver: ScreenVideoDriver::Agent,
                author: Some(author.clone()),
            })
        })
        .collect();
    assert_eq!(drain(watching.take_touches().unwrap()).await, expected);
    assert!(drain(sending.take_touches().unwrap()).await.is_empty());

    sender.close();
    watcher.close();
    fixture.runtime.shutdown().await;
}

#[test]
fn an_interactive_pointer_carries_one_through_five_fingers() {
    let at: NormalizedPoint = point(0.5, 0.5);
    assert!(InteractivePointerEvent::together("g", 1, InteractivePointerPhase::Began, &[]).is_err());
    assert!(InteractivePointerEvent::together("g", 1, InteractivePointerPhase::Began, &[at; 6]).is_err());
    let five = InteractivePointerEvent::together("g", 1, InteractivePointerPhase::Began, &[at; 5]).unwrap();
    assert_eq!(five.finger_count(), 5);
    let single = InteractivePointerEvent::together("g", 1, InteractivePointerPhase::Began, &[at]).unwrap();
    assert_eq!(single.points(), [at]);
    assert_eq!(single.point(), at);
}
