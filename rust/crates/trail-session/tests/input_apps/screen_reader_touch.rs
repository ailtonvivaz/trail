//! Every touch reaches a screen reader that explores by touch as a person's finger: an element's
//! double tap first touches the element only when the reader is there to hear it, a live pointer
//! reaches it as a person's swipe or exploration, and a quick swipe request at a person's speed.

use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, ElementTarget, ElementTargetSelectors,
    InputAction, InputActionRequest, InputCompletionPolicy, InputDuration, InputResolution, InputResolutionMethod,
    InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PerceptionRole, PerformedTouch,
    PhysicalInputAction, PlatformActionResult, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenReaderKind,
    ScreenReaderPointerShaper, ScreenReaderState, ScreenReaderTouch, ScreenRect, ScreenVideoEvent, ScreenVideoRequest,
    SessionClientKind, SessionOperationKind, TimedPointerEvent,
};
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeScreenVideoDevice, FakeSessionAdapter};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator};

use crate::input_apps::common::{screenshot, short_sleep_runtime, small_geometry};
use crate::input_apps::support::{owner, started_device};

const APPLICATION: &str = "com.example.app";
const ACTION_ID: &str = "8f0c2f9e-6f4a-4a7e-9d1b-3c2a5e7b9a10";
const GESTURE_ID: &str = "gesture-1";

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn target() -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some("pay".to_owned()),
        ..ElementTargetSelectors::default()
    })
    .unwrap()
}

fn element_point() -> NormalizedPoint {
    NormalizedPoint::new(0.5, 0.25).unwrap()
}

/// An action on a video's timeline: when, which, and its points as (x, y, milliseconds).
#[derive(Debug, PartialEq)]
struct Recorded {
    t: u64,
    name: String,
    points: Vec<(f64, f64, u64)>,
}

impl Recorded {
    fn new(t: u64, name: &str, points: &[(f64, f64, u64)]) -> Self {
        Self { t, name: name.to_owned(), points: points.to_vec() }
    }
}

/// One app with a "pay" button, a platform that records every action and reports the touch an
/// element action makes, and a screen that can be recorded.
struct Fixture {
    device_id: DeviceId,
    runtime: Arc<RuntimeCoordinator>,
    calls: Arc<Mutex<Vec<PlatformInputAction>>>,
    directory: PathBuf,
}

impl Fixture {
    fn new(reader: Option<ScreenReaderState>) -> Self {
        let directory = std::env::temp_dir().join(format!("screen-reader-touch-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&directory).unwrap();
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "reader-touch-device").unwrap();
        let geometry = small_geometry();
        let mut button = PlatformPerceptionNode::new(
            1,
            Some(0),
            PerceptionRole::Button,
            "Button",
            ScreenRect::new(10.0, 30.0, 80.0, 40.0).unwrap(),
            true,
        );
        button.accessibility_identifier = Some("pay".to_owned());
        let perception = PlatformPerceptionObservation::new(
            APPLICATION,
            geometry,
            vec![
                PlatformPerceptionNode::new(
                    0,
                    None,
                    PerceptionRole::Application,
                    "Application",
                    geometry.viewport_in_screen_points,
                    true,
                ),
                button,
            ],
        );
        let calls = Arc::new(Mutex::new(Vec::<PlatformInputAction>::new()));
        let recorded = calls.clone();
        let mut input = FakeInputFixture::with_operation(move |action| {
            lock(&recorded).push(action.clone());
            // As a platform does: an element touch reports where it touched.
            let element = element_point();
            let touches = match action {
                PlatformInputAction::Element(PlatformElementInputAction::Tap { .. }) => {
                    vec![PerformedTouch::tap(element, 0)]
                }
                PlatformInputAction::Element(PlatformElementInputAction::DoubleTap { .. }) => {
                    vec![PerformedTouch::double_tap(element, 0)]
                }
                _ => Vec::new(),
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
        input.screen_reader = reader;
        let mut output = FakeOutputFixture::new(
            geometry,
            screenshot(200, 400, geometry),
            HashMap::from([(APPLICATION.to_owned(), perception)]),
        );
        output.screen_video = Some(Arc::new(FakeScreenVideoDevice::new(false)));
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-simulator",
            DeviceNamespace::IosSimulator,
            vec![started_device(&device_id, "boot-reader-touch")],
            Some(output),
            Some(input),
            None,
        ));
        // The settle wait ends at once and moves time to its end.
        let runtime = short_sleep_runtime("daemon-reader-touch", adapter, 0);
        Self { device_id, runtime, calls, directory }
    }

    async fn with_session<T, F, Fut>(&self, body: F) -> T
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = trail_base::TrailResult<T>>,
    {
        let client = owner(SessionClientKind::Test, "reader-touch", "input", "reader-touch");
        self.runtime.with_session(&self.device_id, &client, SessionOperationKind::Change, body).await.unwrap()
    }

    fn double_tap() -> InputActionRequest {
        Self::double_tap_as(ACTION_ID)
    }

    fn double_tap_as(action_id: &str) -> InputActionRequest {
        let query = ElementQuery::new(ElementQueryFields {
            accessibility_identifier: Some("pay".to_owned()),
            ..ElementQueryFields::default()
        })
        .unwrap();
        InputActionRequest::new(
            action_id,
            InputAction::Element(Box::new(ElementInputAction::DoubleTap {
                application: ApplicationTarget::identifier(APPLICATION).unwrap(),
                query,
            })),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            false,
        )
        .unwrap()
    }

    fn dispatched(&self) -> Vec<PlatformInputAction> {
        lock(&self.calls).clone()
    }

    /// Every action on the video's timeline, in the order it was written.
    fn recorded_actions(&self) -> Vec<Recorded> {
        let timeline = std::fs::read_to_string(self.directory.join(ScreenVideoRequest::TIMELINE_FILENAME)).unwrap();
        timeline
            .lines()
            .map(|line| serde_json::from_str::<ScreenVideoEvent>(line).unwrap())
            .filter_map(|event| {
                let t = event.t;
                event.action.map(|action| {
                    let points = action.points.iter().map(|point| (point.x, point.y, point.ms)).collect();
                    Recorded { t, name: action.name, points }
                })
            })
            .collect()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.directory) {
            // A folder already gone is what the test wanted.
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound, "{error}");
        }
    }
}

// MARK: Element double tap

#[tokio::test]
async fn with_the_reader_on_an_element_double_tap_touches_the_element_waits_then_double_taps_it() {
    let fixture = Fixture::new(Some(ScreenReaderState::new(true, ScreenReaderKind::VoiceOver)));
    let directory = fixture.directory.clone();
    fixture
        .with_session(|access| {
            let directory = directory.clone();
            async move {
                let video = access.start_screen_video(directory, false, None).await?;
                access.perform_input(Fixture::double_tap()).await?;
                Ok(video.timeline)
            }
        })
        .await;

    assert_eq!(
        fixture.dispatched(),
        [
            PlatformInputAction::Element(PlatformElementInputAction::Tap {
                application_id: APPLICATION.to_owned(),
                target: target()
            }),
            PlatformInputAction::Element(PlatformElementInputAction::DoubleTap {
                application_id: APPLICATION.to_owned(),
                target: target()
            }),
        ]
    );
    assert_eq!(
        fixture.recorded_actions(),
        [
            Recorded::new(0, "doubleTap", &[]),
            Recorded::new(0, "tap", &[(0.5, 0.25, 0)]),
            Recorded::new(ScreenReaderTouch::FOCUS_SETTLE_NANOSECONDS, "doubleTap", &[(0.5, 0.25, 0)]),
        ]
    );
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_touch_right_after_another_touch_waits_so_the_reader_does_not_join_the_two() {
    let fixture = Fixture::new(Some(ScreenReaderState::new(true, ScreenReaderKind::TalkBack)));
    let directory = fixture.directory.clone();
    fixture
        .with_session(|access| {
            let directory = directory.clone();
            async move {
                let video = access.start_screen_video(directory, false, None).await?;
                access.perform_input(Fixture::double_tap()).await?;
                access.perform_input(Fixture::double_tap_as("8f0c2f9e-6f4a-4a7e-9d1b-3c2a5e7b9a11")).await?;
                Ok(video.timeline)
            }
        })
        .await;

    let settle = ScreenReaderTouch::FOCUS_SETTLE_NANOSECONDS;
    let touches: Vec<_> = fixture
        .recorded_actions()
        .into_iter()
        .filter(|action| !action.points.is_empty())
        .map(|action| action.t)
        .collect();
    assert_eq!(touches, [0, settle, 2 * settle, 3 * settle]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn with_the_reader_off_absent_or_passed_by_the_hosts_touches_the_double_tap_goes_alone() {
    let mut passed_by_host = ScreenReaderState::new(true, ScreenReaderKind::VoiceOver);
    passed_by_host.touch_reaches_reader = Some(false);
    let readers = [None, Some(ScreenReaderState::new(false, ScreenReaderKind::VoiceOver)), Some(passed_by_host)];
    for reader in readers {
        let fixture = Fixture::new(reader.clone());

        fixture.with_session(|access| async move { access.perform_input(Fixture::double_tap()).await }).await;

        assert_eq!(
            fixture.dispatched(),
            [PlatformInputAction::Element(PlatformElementInputAction::DoubleTap {
                application_id: APPLICATION.to_owned(),
                target: target(),
            })],
            "{reader:?}"
        );
        fixture.runtime.shutdown().await;
    }
}

#[test]
fn only_a_double_tap_or_a_long_press_on_an_element_is_preceded_by_a_touch_on_it() {
    let hold = InputDuration::new(650).unwrap();
    let cases = [
        (PlatformElementInputAction::Tap { application_id: "app".to_owned(), target: target() }, false),
        (PlatformElementInputAction::DoubleTap { application_id: "app".to_owned(), target: target() }, true),
        (
            PlatformElementInputAction::LongPress {
                application_id: "app".to_owned(),
                target: target(),
                duration: hold,
            },
            true,
        ),
        (
            PlatformElementInputAction::Type {
                application_id: "app".to_owned(),
                target: target(),
                text: "a".to_owned(),
            },
            false,
        ),
        (
            PlatformElementInputAction::Fill {
                application_id: "app".to_owned(),
                target: target(),
                text: "a".to_owned(),
            },
            false,
        ),
    ];
    let reader = ScreenReaderState::new(true, ScreenReaderKind::TalkBack);
    for (action, focuses) in cases {
        let request = platform_request(PlatformInputAction::Element(action.clone()));
        let expected = focuses.then(|| {
            platform_request(PlatformInputAction::Element(PlatformElementInputAction::Tap {
                application_id: "app".to_owned(),
                target: target(),
            }))
        });
        assert_eq!(ScreenReaderTouch::focus_request(&request, Some(&reader)), expected, "{action:?}");
    }
}

#[test]
fn a_physical_touch_goes_to_the_reader_as_it_is() {
    let request = platform_request(PlatformInputAction::Physical(PhysicalInputAction::DoubleTap {
        point: NormalizedPoint::new(0.5, 0.5).unwrap(),
    }));
    let reader = ScreenReaderState::new(true, ScreenReaderKind::VoiceOver);
    assert_eq!(ScreenReaderTouch::focus_request(&request, Some(&reader)), None);
}

fn platform_request(action: PlatformInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: "action-1".to_owned(),
        action,
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

// MARK: Live pointer

fn pointer(sequence: u64, phase: InteractivePointerPhase, x: f64) -> InteractivePointerEvent {
    InteractivePointerEvent::together(GESTURE_ID, sequence, phase, &[NormalizedPoint::new(x, 0.7).unwrap()]).unwrap()
}

/// Each event as `sequence phase x-in-millionths offset`.
fn described(sent: &[TimedPointerEvent]) -> Vec<String> {
    sent.iter()
        .map(|timed| {
            format!(
                "{} {} {} {}",
                timed.event.sequence,
                timed.event.phase().as_str(),
                (timed.event.point().x * 1e6).round() as i64,
                timed.offset_nanoseconds
            )
        })
        .collect()
}

// A mouse drag on a mirror takes 200 to 300 ms; the reader reads a swipe only up to about 200 ms and
// explores past it, so a quick drag reaches it as a person's swipe.
#[test]
fn a_one_finger_drag_that_lifts_within_the_window_reaches_the_reader_as_a_persons_swipe() {
    let mut shaper = ScreenReaderPointerShaper::new();
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    // Frames that come while the reader state is read wait with the first one.
    assert_eq!(shaper.receive(pointer(2, InteractivePointerPhase::Moved, 0.5), 120_000_000).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);

    let sent = shaper.receive(pointer(9, InteractivePointerPhase::Ended, 0.75), 280_000_000).unwrap();

    // Numbered from one; points to a millionth of the screen, the precision the timeline keeps.
    assert_eq!(
        described(&sent),
        [
            "1 began 300000 0",
            "2 moved 390000 20000000",
            "3 moved 480000 40000000",
            "4 moved 570000 60000000",
            "5 moved 660000 80000000",
            "6 ended 750000 100000000",
        ]
    );
    assert_eq!(shaper.deadline(GESTURE_ID), None);
}

#[test]
fn a_tap_reaches_the_reader_with_its_own_length_so_two_make_a_double_tap() {
    let mut shaper = ScreenReaderPointerShaper::new();
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.5), 0).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);

    let sent = shaper.receive(pointer(4, InteractivePointerPhase::Ended, 0.5), 80_000_000).unwrap();

    assert_eq!(described(&sent), ["1 began 500000 0", "2 ended 500000 80000000"]);
}

#[test]
fn a_finger_still_down_after_the_window_goes_down_where_it_is_and_explores_live_numbered_from_one() {
    let mut shaper = ScreenReaderPointerShaper::new();
    let window = ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS;
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);
    assert_eq!(shaper.deadline(GESTURE_ID), Some(window));
    assert_eq!(shaper.receive(pointer(2, InteractivePointerPhase::Moved, 0.35), window / 2).unwrap(), []);

    let mut sent = shaper.receive(pointer(3, InteractivePointerPhase::Moved, 0.4), window).unwrap();
    sent.extend(shaper.receive(pointer(4, InteractivePointerPhase::Moved, 0.45), window + 1).unwrap());
    sent.extend(shaper.receive(pointer(5, InteractivePointerPhase::Ended, 0.45), window + 2).unwrap());

    assert_eq!(described(&sent), ["1 began 400000 0", "2 moved 450000 0", "3 ended 450000 0"]);
}

#[test]
fn a_finger_held_still_past_the_window_goes_down_when_the_window_runs_out() {
    let mut shaper = ScreenReaderPointerShaper::new();
    let window = ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS;
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);
    assert_eq!(shaper.expire(GESTURE_ID, window - 1).unwrap(), []);

    let mut sent = shaper.expire(GESTURE_ID, window).unwrap();
    sent.extend(shaper.receive(pointer(2, InteractivePointerPhase::Ended, 0.3), window * 2).unwrap());

    assert_eq!(described(&sent), ["1 began 300000 0", "2 ended 300000 0"]);
}

#[test]
fn with_the_reader_off_the_frames_that_waited_for_the_decision_go_as_they_came_then_the_rest_pass() {
    let mut shaper = ScreenReaderPointerShaper::new();
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    assert_eq!(shaper.receive(pointer(2, InteractivePointerPhase::Moved, 0.4), 1).unwrap(), []);

    let mut sent = shaper.decide(GESTURE_ID, false).unwrap();
    sent.extend(shaper.receive(pointer(3, InteractivePointerPhase::Ended, 0.7), 2).unwrap());

    assert_eq!(described(&sent), ["1 began 300000 0", "2 moved 400000 0", "3 ended 700000 0"]);
}

#[test]
fn a_gesture_that_never_reaches_the_device_is_forgotten_so_its_next_frames_pass_as_they_come() {
    let mut shaper = ScreenReaderPointerShaper::new();
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);

    shaper.forget(GESTURE_ID);

    assert_eq!(shaper.deadline(GESTURE_ID), None);
    assert_eq!(shaper.expire(GESTURE_ID, ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS).unwrap(), []);
}

#[test]
fn a_cancelled_held_gesture_sends_nothing() {
    let mut shaper = ScreenReaderPointerShaper::new();
    assert_eq!(shaper.receive(pointer(1, InteractivePointerPhase::Began, 0.3), 0).unwrap(), []);
    assert_eq!(shaper.decide(GESTURE_ID, true).unwrap(), []);
    assert_eq!(shaper.receive(pointer(2, InteractivePointerPhase::Cancelled, 0.7), 1).unwrap(), []);
    assert_eq!(shaper.deadline(GESTURE_ID), None);
}

// MARK: Swipe request

#[test]
fn a_swipe_request_that_lifts_within_the_window_reaches_the_reader_at_a_persons_speed() {
    // (requested ms, reader on, scrolls past the reader, expected ms)
    let cases = [
        (300, true, false, 100),
        (400, true, false, 100),
        (600, true, false, 600),
        (300, false, false, 300),
        (300, true, true, 300),
    ];
    let from = NormalizedPoint::new(0.3, 0.7).unwrap();
    let to = NormalizedPoint::new(0.7, 0.7).unwrap();
    for (milliseconds, reader_on, scrolls_past, expected) in cases {
        let swipe = |milliseconds| {
            InputAction::Physical(PhysicalInputAction::Swipe {
                from,
                to,
                duration: InputDuration::new(milliseconds).unwrap(),
            })
        };
        let request = InputActionRequest::new(
            ACTION_ID,
            swipe(milliseconds),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            scrolls_past,
        )
        .unwrap();
        let reader = ScreenReaderState::new(reader_on, ScreenReaderKind::VoiceOver);

        let shaped = ScreenReaderTouch::reader_request(request, Some(&reader)).unwrap();

        assert_eq!(shaped.action, swipe(expected), "{milliseconds} ms, reader {reader_on}, past {scrolls_past}");
    }
}
