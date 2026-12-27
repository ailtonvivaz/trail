//! What a video keeps of the input dispatched through its Session: every action, whoever sent it,
//! the touches the platform reports, and a live pointer as one touch with its whole path.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use trail_base::DeviceNamespace;
use trail_device::DeviceDescriptor;
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, InputAction, InputCompletionPolicy,
    InputResolution, InputResolutionMethod, InteractivePointerEvent, InteractivePointerPhase, PerceptionRole,
    PerformedTouch, PhysicalInputAction, PlatformActionResult, PlatformInputAction, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, ScreenVideoAction, ScreenVideoDriver, ScreenVideoEvent,
    ScreenVideoEventKind, ScreenVideoRequest, SessionClientKind, SessionOwnerRequest,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeScreenVideoDevice, FakeSessionAdapter};

use crate::output::helpers::{geometry, png_header, point, rect, request};
use crate::output::support::{device_id, runtime_with, started_device};

const APPLICATION_ID: &str = "com.example.app";

struct Fixture {
    device: DeviceDescriptor,
    runtime: Arc<RuntimeCoordinator>,
    directory: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let directory = std::env::temp_dir().join(format!("screen-video-trace-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&directory).unwrap();
        let device = started_device(&device_id("trace-device"), "boot-trace");
        let geometry = geometry();
        let root = PlatformPerceptionNode::new(
            0,
            None,
            PerceptionRole::Application,
            "Application",
            geometry.viewport_in_screen_points,
            true,
        );
        let mut button = PlatformPerceptionNode::new(
            1,
            Some(0),
            PerceptionRole::Button,
            "Button",
            rect(10.0, 20.0, 80.0, 44.0),
            true,
        );
        button.accessibility_identifier = Some("continue".to_owned());
        let perception = PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, button]);
        let screenshot = PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap();
        let mut output =
            FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION_ID.to_owned(), perception)]));
        output.screen_video = Some(Arc::new(FakeScreenVideoDevice::new(false)));
        // A physical action touches where it says; an element tap touches the element's center.
        let input = FakeInputFixture::with_operation(move |action| {
            let element = point(0.5, 0.5);
            let touches = match action {
                PlatformInputAction::Physical(physical) => {
                    PerformedTouch::from_action(physical, 0).into_iter().collect()
                }
                PlatformInputAction::Element(_) => vec![PerformedTouch::tap(element, 40)],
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
        Self { device, runtime: runtime_with(vec![adapter], 0).unwrap().runtime, directory }
    }

    /// The actions on the video's timeline, in the order they were written.
    fn actions(&self) -> Vec<ScreenVideoAction> {
        let timeline = std::fs::read_to_string(self.directory.join(ScreenVideoRequest::TIMELINE_FILENAME)).unwrap();
        timeline
            .lines()
            .map(|line| serde_json::from_str::<ScreenVideoEvent>(line).unwrap())
            .filter(|event| event.kind == ScreenVideoEventKind::Action)
            .filter_map(|event| event.action)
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

fn owner(kind: SessionClientKind, suffix: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(kind, format!("trace-{suffix}"), "trace.test", format!("trace-{suffix}"), None).unwrap()
}

fn action_id(suffix: u64) -> String {
    format!("00000000-0000-0000-0000-{suffix:012}")
}

/// The points of `action` as (x, y, milliseconds).
fn points(action: &ScreenVideoAction) -> Vec<(f64, f64, u64)> {
    action.points.iter().map(|point| (point.x, point.y, point.ms)).collect()
}

#[tokio::test]
async fn every_action_dispatched_through_the_session_lands_on_the_video_whoever_sent_it() {
    let fixture = Fixture::new();
    let recorder = fixture
        .runtime
        .open_session(&fixture.device.device_id, &owner(SessionClientKind::Desktop, "recorder"))
        .await
        .unwrap();
    let agent = fixture
        .runtime
        .open_session(&fixture.device.device_id, &owner(SessionClientKind::Test, "agent"))
        .await
        .unwrap();
    let video = recorder.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    let tap = InputAction::Physical(PhysicalInputAction::Tap { point: point(0.25, 0.75) });
    agent.access().perform_input(request(action_id(1), tap, InputCompletionPolicy::dispatch())).await.unwrap();
    let typing = InputAction::Physical(PhysicalInputAction::TypeFocused { text: "Ada".to_owned() });
    recorder.access().perform_input(request(action_id(2), typing, InputCompletionPolicy::dispatch())).await.unwrap();
    video.stop().await;

    let actions = fixture.actions();
    assert_eq!(actions.len(), 2, "{actions:?}");
    assert_eq!(actions[0].name, "tap");
    assert_eq!(actions[0].driver, ScreenVideoDriver::Agent);
    assert_eq!(points(&actions[0]), [(0.25, 0.75, 0)]);
    // The person typed through the desktop; the text is kept, as evidence keeps it.
    assert_eq!(actions[1].name, "type");
    assert_eq!(actions[1].driver, ScreenVideoDriver::Human);
    assert_eq!(actions[1].text.as_deref(), Some("Ada"));
    agent.close();
    recorder.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_action_keeps_the_touch_the_platform_reports_at_the_moment_its_finger_went_down() {
    let fixture = Fixture::new();
    let handle = fixture
        .runtime
        .open_session(&fixture.device.device_id, &owner(SessionClientKind::Test, "element"))
        .await
        .unwrap();
    let video = handle.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    let query = ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("continue".to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap();
    let tap = ElementInputAction::Tap { application: ApplicationTarget::identifier(APPLICATION_ID).unwrap(), query };
    handle
        .access()
        .perform_input(request(action_id(1), InputAction::Element(Box::new(tap)), InputCompletionPolicy::dispatch()))
        .await
        .unwrap();
    video.stop().await;

    // The action as asked (an element tap has no point until resolved), then the finger the
    // platform put down, 40 ms into its dispatch.
    let actions = fixture.actions();
    assert_eq!(actions.len(), 2, "{actions:?}");
    assert_eq!((actions[0].name.as_str(), points(&actions[0])), ("tap", Vec::new()));
    assert_eq!((actions[1].name.as_str(), points(&actions[1])), ("tap", vec![(0.5, 0.5, 0)]));
    assert_eq!(actions[1].duration_milliseconds, Some(0));
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_live_pointer_becomes_one_touch_with_its_whole_path_when_it_ends() {
    let fixture = Fixture::new();
    let mirror = fixture
        .runtime
        .open_session(&fixture.device.device_id, &owner(SessionClientKind::Desktop, "mirror"))
        .await
        .unwrap();
    let video = mirror.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    let path = [
        (InteractivePointerPhase::Began, point(0.2, 0.2)),
        (InteractivePointerPhase::Moved, point(0.4, 0.4)),
        (InteractivePointerPhase::Ended, point(0.6, 0.6)),
    ];
    for (sequence, (phase, at)) in (1..).zip(path) {
        let event = InteractivePointerEvent::together("g1", sequence, phase, &[at]).unwrap();
        mirror.access().perform_interactive_pointer(event).await.unwrap();
    }
    let cancelled =
        [(InteractivePointerPhase::Began, point(0.1, 0.9)), (InteractivePointerPhase::Cancelled, point(0.1, 0.9))];
    for (sequence, (phase, at)) in (1..).zip(cancelled) {
        let event = InteractivePointerEvent::together("g2", sequence, phase, &[at]).unwrap();
        mirror.access().perform_interactive_pointer(event).await.unwrap();
    }
    video.stop().await;

    let actions = fixture.actions();
    assert_eq!(actions.len(), 2, "{actions:?}");
    assert_eq!(actions[0].name, "touch");
    assert_eq!(actions[0].driver, ScreenVideoDriver::Human);
    assert_eq!(points(&actions[0]), [(0.2, 0.2, 0), (0.4, 0.4, 0), (0.6, 0.6, 0)]);
    assert_eq!(actions[0].duration_milliseconds, Some(0));
    assert_eq!(actions[1].name, "touchCancelled");
    assert_eq!(points(&actions[1]), [(0.1, 0.9, 0), (0.1, 0.9, 0)]);
    mirror.close();
    fixture.runtime.shutdown().await;
}
