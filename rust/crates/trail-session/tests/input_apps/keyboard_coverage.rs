use std::collections::HashMap;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode, TrailErrorDetail};
use trail_runtime::{
    ApplicationTarget, ElementGrounding, ElementInputAction, ElementQuery, ElementQueryFields, InputAction,
    InputActionRequest, InputCompletionPolicy, PerceptionRole, PlatformActionResult, PlatformPerceptionNode,
    PlatformPerceptionObservation, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionClientKind,
    SessionOperationKind,
};
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, FakeSessionStage};

use crate::input_apps::common::{capture_trail_error, screenshot, short_sleep_runtime};
use crate::input_apps::support::{owner, started_device};

const APPLICATION: &str = "com.example.app";

/// The Android Runner's shape: the app's window, then the keyboard's as one leaf.
fn observation(button_y: f64, keyboard: bool) -> PlatformPerceptionObservation {
    let screen = ScreenRect::new(0.0, 0.0, 400.0, 800.0).unwrap();
    let mut button = PlatformPerceptionNode::new(
        2,
        Some(1),
        PerceptionRole::Button,
        "android.widget.Button",
        ScreenRect::new(20.0, button_y, 360.0, 48.0).unwrap(),
        true,
    );
    button.label = Some("Search".to_owned());
    let mut nodes = vec![
        PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "android.app.Application", screen, true),
        PlatformPerceptionNode::new(1, Some(0), PerceptionRole::Window, "android.view.Window", screen, true),
        button,
    ];
    if keyboard {
        nodes.push(PlatformPerceptionNode::new(
            nodes.len(),
            Some(0),
            PerceptionRole::Keyboard,
            "android.view.Window",
            ScreenRect::new(0.0, 500.0, 400.0, 300.0).unwrap(),
            true,
        ));
    }
    let geometry =
        ScreenGeometry::new(screen, Some(ScreenPixelSize::new(800, 1_600).unwrap()), 2.0, None, None, None).unwrap();
    let mut observation = PlatformPerceptionObservation::new(APPLICATION, geometry, nodes);
    observation.keyboard_visible = Some(keyboard);
    observation
}

#[tokio::test]
async fn a_covered_android_target_sends_neither_back_nor_the_tap() {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "keyboard-device").unwrap();
    let screen = observation(600.0, true);
    let geometry = screen.geometry;
    let mut input = FakeInputFixture::with_result(PlatformActionResult {
        resolution: None,
        resolution_nanoseconds: 10,
        dispatch_nanoseconds: 20,
        touches: Vec::new(),
    });
    input.element_grounding = ElementGrounding::Runtime;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::AndroidEmulator,
        vec![started_device(&device_id, "boot-keyboard")],
        Some(FakeOutputFixture::new(
            geometry,
            screenshot(800, 1_600, geometry),
            HashMap::from([(APPLICATION.to_owned(), screen)]),
        )),
        Some(input),
        None,
    ));
    let runtime = short_sleep_runtime("daemon-keyboard", adapter.clone(), 1_000_000_000);
    let request = InputActionRequest::new(
        "00000000-0000-0000-0000-000000000001",
        InputAction::Element(Box::new(ElementInputAction::Tap {
            application: ApplicationTarget::identifier(APPLICATION).unwrap(),
            query: ElementQuery::new(ElementQueryFields {
                label: Some("Search".to_owned()),
                ..ElementQueryFields::default()
            })
            .unwrap(),
        })),
        InputCompletionPolicy::dispatch(),
        false,
        None,
        false,
    )
    .unwrap();

    let client = owner(SessionClientKind::Test, "keyboard", "input.tap", "keyboard");
    let error =
        capture_trail_error(runtime.with_session(&device_id, &client, SessionOperationKind::Change, |access| {
            let request = request.clone();
            async move { access.perform_input(request).await }
        }))
        .await;
    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert!(error.details.contains(&TrailErrorDetail::new("cause", "keyboard")));

    let inputs: Vec<String> = adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.stage == FakeSessionStage::Input)
        .map(|event| event.detail)
        .collect();
    assert!(inputs.is_empty(), "{inputs:?}");
    runtime.shutdown().await;
}
