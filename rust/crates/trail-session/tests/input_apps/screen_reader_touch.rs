//! Every touch reaches a screen reader that explores by touch as a person's finger: an element's
//! double tap first touches the element only when the reader is there to hear it.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, ElementTarget, ElementTargetSelectors,
    InputAction, InputActionRequest, InputCompletionPolicy, InputResolution, InputResolutionMethod, NormalizedPoint,
    PerceptionRole, PerformedTouch, PlatformActionResult, PlatformElementInputAction, PlatformInputAction,
    PlatformPerceptionNode, PlatformPerceptionObservation, ScreenReaderKind, ScreenReaderState, ScreenRect,
    SessionClientKind, SessionOperationKind,
};
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter};

use crate::common::{screenshot, short_sleep_runtime, small_geometry};
use crate::support::{owner, started_device};

const APPLICATION: &str = "com.example.app";

#[tokio::test]
async fn with_the_reader_off_absent_or_passed_by_the_hosts_touches_the_double_tap_goes_alone() {
    let mut passed_by_host = ScreenReaderState::new(true, ScreenReaderKind::VoiceOver);
    passed_by_host.touch_reaches_reader = Some(false);
    let readers = [None, Some(ScreenReaderState::new(false, ScreenReaderKind::VoiceOver)), Some(passed_by_host)];
    for reader in readers {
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
            recorded.lock().unwrap().push(action.clone());
            // As a platform does: an element touch reports where it touched.
            let element = NormalizedPoint::new(0.5, 0.25).unwrap();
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
        input.screen_reader = reader.clone();
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-simulator",
            DeviceNamespace::IosSimulator,
            vec![started_device(&device_id, "boot-reader-touch")],
            Some(FakeOutputFixture::new(
                geometry,
                screenshot(200, 400, geometry),
                HashMap::from([(APPLICATION.to_owned(), perception)]),
            )),
            Some(input),
            None,
        ));
        // The settle wait ends at once and moves time to its end.
        let runtime = short_sleep_runtime("daemon-reader-touch", adapter, 0);
        let query = ElementQuery::new(ElementQueryFields {
            accessibility_identifier: Some("pay".to_owned()),
            ..ElementQueryFields::default()
        })
        .unwrap();
        let request = InputActionRequest::new(
            "8f0c2f9e-6f4a-4a7e-9d1b-3c2a5e7b9a10",
            InputAction::Element(Box::new(ElementInputAction::DoubleTap {
                application: ApplicationTarget::identifier(APPLICATION).unwrap(),
                query,
            })),
            InputCompletionPolicy::dispatch(),
            false,
            None,
            false,
        )
        .unwrap();

        let client = owner(SessionClientKind::Test, "reader-touch", "input", "reader-touch");
        runtime
            .with_session(&device_id, &client, SessionOperationKind::Change, |access| {
                let request = request.clone();
                async move { access.perform_input(request).await }
            })
            .await
            .unwrap();

        let target = ElementTarget::new(ElementTargetSelectors {
            accessibility_identifier: Some("pay".to_owned()),
            ..ElementTargetSelectors::default()
        })
        .unwrap();
        assert_eq!(
            *calls.lock().unwrap(),
            [PlatformInputAction::Element(PlatformElementInputAction::DoubleTap {
                application_id: APPLICATION.to_owned(),
                target,
            })],
            "{reader:?}"
        );
        runtime.shutdown().await;
    }
}
