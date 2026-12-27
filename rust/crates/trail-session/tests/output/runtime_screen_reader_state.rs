//! The device's screen reader on input receipts and as a precondition of an action.

use std::sync::Arc;

use trail_base::{
    DeviceNamespace, RuntimeIdGenerator, TrailErrorCode, TrailErrorDetail, TrailResult, UuidRuntimeIdGenerator,
};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    ActionReceipt, InputAction, InputActionRequest, InputCompletionPolicy, InputDuration, InputResolution,
    InputResolutionMethod, PhysicalInputAction, PlatformActionResult, ScreenReaderExpectation, ScreenReaderKind,
    ScreenReaderState, SessionClientKind, SessionOperationKind,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeInputFixture, FakeSessionAdapter, FakeSessionStage};

use crate::output::helpers::{geometry, point};
use crate::output::support::{device_id, owner, runtime_with, started_device};

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture(reader: Option<ScreenReaderState>) -> Fixture {
    let device = started_device(&device_id("reader-device"), "boot-reader");
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(point(0.5, 0.5));
    resolution.geometry = Some(geometry());
    let mut input = FakeInputFixture::with_result(PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 10,
        dispatch_nanoseconds: 20,
        touches: Vec::new(),
    });
    input.screen_reader = reader;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        None,
        Some(input),
        None,
    ));
    let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;
    Fixture { device, adapter, runtime }
}

fn action_id() -> String {
    UuidRuntimeIdGenerator.make_id("action").trim_start_matches("action-").to_lowercase()
}

fn tap(expect: Option<ScreenReaderExpectation>) -> InputActionRequest {
    InputActionRequest::new(
        action_id(),
        InputAction::Physical(PhysicalInputAction::Tap { point: point(0.5, 0.5) }),
        InputCompletionPolicy::dispatch(),
        false,
        expect,
        false,
    )
    .unwrap()
}

async fn perform(fixture: &Fixture, correlation: &str, request: InputActionRequest) -> TrailResult<ActionReceipt> {
    let owner = owner(SessionClientKind::Test, "screen-reader-runtime-tests", "input", correlation);
    fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner, SessionOperationKind::Change, |access| {
            let request = request.clone();
            async move { access.perform_input(request).await }
        })
        .await
}

fn reached_input(fixture: &Fixture) -> bool {
    fixture.adapter.recorded_events().iter().any(|event| event.stage == FakeSessionStage::Input)
}

#[tokio::test]
async fn every_input_receipt_carries_the_reader_state() {
    let fixture = fixture(Some(ScreenReaderState::new(true, ScreenReaderKind::TalkBack)));
    let receipt = perform(&fixture, "receipt", tap(None)).await.unwrap();
    assert_eq!(receipt.screen_reader, Some(ScreenReaderState::new(true, ScreenReaderKind::TalkBack)));
}

#[tokio::test]
async fn a_matching_expectation_runs_the_action() {
    let fixture = fixture(Some(ScreenReaderState::new(false, ScreenReaderKind::VoiceOver)));
    let receipt = perform(&fixture, "match", tap(Some(ScreenReaderExpectation::Off))).await.unwrap();
    assert_eq!(receipt.screen_reader.map(|state| state.enabled), Some(false));
    assert!(reached_input(&fixture));
}

#[tokio::test]
async fn a_different_state_fails_typed_and_nothing_reaches_the_device() {
    let cases = [
        (Some(ScreenReaderState::new(true, ScreenReaderKind::VoiceOver)), ScreenReaderExpectation::Off, "on"),
        (Some(ScreenReaderState::new(false, ScreenReaderKind::TalkBack)), ScreenReaderExpectation::On, "off"),
        (None, ScreenReaderExpectation::On, "off"),
    ];
    for (state, expect, actual) in cases {
        let fixture = fixture(state);
        let error = perform(&fixture, "mismatch", tap(Some(expect))).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::ScreenReaderStateMismatch);
        assert!(error.details.contains(&TrailErrorDetail::new("expected", expect.as_str())));
        assert!(error.details.contains(&TrailErrorDetail::new("actual", actual)));
        assert!(!reached_input(&fixture));
    }
}

#[tokio::test]
async fn a_device_without_a_reader_reads_as_off_and_leaves_the_receipt_field_out() {
    let fixture = fixture(None);
    let receipt = perform(&fixture, "none", tap(Some(ScreenReaderExpectation::Off))).await.unwrap();
    assert_eq!(receipt.screen_reader, None);
}

#[tokio::test]
async fn a_scroll_swipe_reaches_the_platform_marked_to_go_past_the_reader_only_a_swipe_may_be() {
    let fixture = fixture(Some(ScreenReaderState::new(true, ScreenReaderKind::TalkBack)));
    let swipe = PhysicalInputAction::Swipe {
        from: point(0.5, 0.7),
        to: point(0.5, 0.3),
        duration: InputDuration::new(300).unwrap(),
    };
    let request = InputActionRequest::new(
        action_id(),
        InputAction::Physical(swipe),
        InputCompletionPolicy::dispatch(),
        false,
        None,
        true,
    )
    .unwrap();
    perform(&fixture, "past-reader", request).await.unwrap();
    let inputs: Vec<String> = fixture
        .adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.stage == FakeSessionStage::Input)
        .map(|event| event.detail)
        .collect();
    assert_eq!(inputs, ["physical:swipe+pastScreenReader"]);

    let tap = InputActionRequest::new(
        action_id(),
        InputAction::Physical(PhysicalInputAction::Tap { point: point(0.5, 0.5) }),
        InputCompletionPolicy::dispatch(),
        false,
        None,
        true,
    );
    assert!(tap.is_err());
}
