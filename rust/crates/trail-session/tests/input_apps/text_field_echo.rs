use std::collections::HashMap;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, ElementGrounding, ElementInputAction, ElementQuery, ElementQueryFields,
    ElementTarget, ElementTargetSelectors, InputAction, InputActionKind, InputActionRequest, InputCompletionPolicy,
    InputCompletionPolicyFields, InputResolution, InputResolutionMethod, PerceptionRole, PlatformActionResult,
    PlatformPerceptionNode, PlatformPerceptionObservation, ScreenRect, SessionClientKind, SessionOperationKind,
    SynchronizationMode, TypedFieldReading,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, FakeSessionStage};

use crate::common::{screenshot, short_sleep_runtime, small_geometry};
use crate::support::{owner, started_device};

const APPLICATION: &str = "app.vivaz.sample";

struct Fixture {
    device_id: DeviceId,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
}

fn field_frame() -> ScreenRect {
    ScreenRect::new(10.0, 20.0, 80.0, 44.0).unwrap()
}

fn field_observation(value: Option<&str>, id: &str, role: PerceptionRole) -> PlatformPerceptionObservation {
    let geometry = small_geometry();
    let mut field = PlatformPerceptionNode::new(1, Some(0), role, "TextField", field_frame(), true);
    field.accessibility_identifier = Some(id.to_owned());
    field.value = value.map(str::to_owned);
    field.focused = Some(true);
    PlatformPerceptionObservation::new(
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
            field,
        ],
    )
}

fn make_fixture(field_value: Option<&str>, role: PerceptionRole) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "fill-device").unwrap();
    let device = started_device(&device_id, "boot-fill");
    let geometry = small_geometry();
    let output_fixture = FakeOutputFixture::new(
        geometry,
        screenshot(200, 400, geometry),
        HashMap::from([(APPLICATION.to_owned(), field_observation(field_value, "field", role))]),
    );
    let mut resolution = InputResolution::new(InputResolutionMethod::NativeElement);
    resolution.target = Some(
        ElementTarget::new(ElementTargetSelectors {
            accessibility_identifier: Some("field".to_owned()),
            role: Some(role),
            ..ElementTargetSelectors::default()
        })
        .unwrap(),
    );
    resolution.frame_in_screen_points = Some(field_frame());
    let mut input_fixture = FakeInputFixture::with_result(PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 10,
        dispatch_nanoseconds: 20,
        touches: Vec::new(),
    });
    input_fixture.element_grounding = ElementGrounding::Runtime;
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device],
        Some(output_fixture),
        Some(input_fixture),
        None,
    ));
    // The settle and completion windows run in virtual time.
    let runtime = short_sleep_runtime("daemon-fill", adapter.clone(), 1_000_000_000);
    Fixture { device_id, adapter, runtime }
}

/// The fake screen never changes, so the completion times out after reading it at least once.
fn short_completion() -> InputCompletionPolicy {
    let mut fields = InputCompletionPolicyFields::mode(SynchronizationMode::Change);
    fields.timeout_milliseconds = Some(300);
    fields.poll_interval_milliseconds = Some(50);
    fields.quiet_window_milliseconds = Some(50);
    InputCompletionPolicy::new(fields).unwrap()
}

fn field_query() -> ElementQuery {
    ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("field".to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap()
}

fn element_request(
    action_id: &str,
    action: ElementInputAction,
    completion: InputCompletionPolicy,
) -> InputActionRequest {
    InputActionRequest::new(action_id, InputAction::Element(Box::new(action)), completion, false, None, false).unwrap()
}

fn type_request(completion: InputCompletionPolicy) -> InputActionRequest {
    element_request(
        "00000000-0000-0000-0000-000000000010",
        ElementInputAction::Type {
            application: ApplicationTarget::identifier(APPLICATION).unwrap(),
            query: field_query(),
            text: "GRU".to_owned(),
        },
        completion,
    )
}

fn fill_request(text: &str, completion: InputCompletionPolicy) -> InputActionRequest {
    element_request(
        "00000000-0000-0000-0000-000000000009",
        ElementInputAction::Fill {
            application: ApplicationTarget::identifier(APPLICATION).unwrap(),
            query: field_query(),
            text: text.to_owned(),
        },
        completion,
    )
}

async fn perform(fixture: &Fixture, suffix: &str, request: InputActionRequest) -> ActionReceipt {
    let owner =
        owner(SessionClientKind::Test, &format!("fill-{suffix}"), "input.fill.test", &format!("correlation-{suffix}"));
    fixture
        .runtime
        .with_session(&fixture.device_id, &owner, SessionOperationKind::Change, |access| {
            let request = request.clone();
            async move { access.perform_input(request).await }
        })
        .await
        .unwrap()
}

fn input_events(fixture: &Fixture) -> Vec<String> {
    fixture
        .adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.stage == FakeSessionStage::Input)
        .map(|event| event.detail)
        .collect()
}

#[tokio::test]
async fn a_type_never_echoes_a_replacement_at_the_same_point() {
    let fixture = make_fixture(Some("old"), PerceptionRole::TextField);
    fixture.adapter.set_perception_sequence(
        vec![
            field_observation(Some("old"), "field", PerceptionRole::TextField),
            field_observation(Some("other"), "replacement", PerceptionRole::TextField),
        ],
        APPLICATION,
    );
    let receipt = perform(&fixture, "replacement-type", type_request(short_completion())).await;
    assert_eq!(receipt.typed_field, None);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_fill_echoes_the_field_as_read_a_clear_included() {
    for (text, field_value) in [("GRU", Some("GRU")), ("", None)] {
        let fixture = make_fixture(field_value, PerceptionRole::TextField);
        let receipt = perform(&fixture, "fill-echo", fill_request(text, short_completion())).await;
        assert_eq!(receipt.kind, InputActionKind::Fill);
        let expected = TypedFieldReading::new(Some(field_value.unwrap_or("").to_owned()), false, false);
        assert_eq!(receipt.typed_field, Some(expected), "{text:?}");
        assert_eq!(input_events(&fixture), ["element:fill"]);
        fixture.runtime.shutdown().await;
    }
}

// A mask may format the text, so a different value is reported, never judged: no error, no second
// fill.
#[tokio::test]
async fn a_fill_reports_a_value_other_than_the_text_without_failing_or_filling_again() {
    for observed in ["123.456.789-09", "Florianopolis - FLGRU"] {
        let fixture = make_fixture(Some(observed), PerceptionRole::TextField);
        let receipt = perform(&fixture, "fill-no-verdict", fill_request("12345678909", short_completion())).await;
        let expected = TypedFieldReading::new(Some(observed.to_owned()), false, false);
        assert_eq!(receipt.typed_field, Some(expected));
        assert_eq!(input_events(&fixture), ["element:fill"]);
        fixture.runtime.shutdown().await;
    }
}

#[tokio::test]
async fn a_fill_into_a_secure_field_never_echoes_its_content() {
    let fixture = make_fixture(Some("•••"), PerceptionRole::SecureTextField);
    let receipt = perform(&fixture, "fill-secure", fill_request("secret", short_completion())).await;
    assert_eq!(receipt.typed_field, Some(TypedFieldReading::new(None, true, false)));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_type_echoes_the_field_from_the_completions_read_without_another_read() {
    let fixture = make_fixture(Some("GRU"), PerceptionRole::TextField);
    let receipt = perform(&fixture, "type-echo", type_request(short_completion())).await;
    assert_eq!(receipt.kind, InputActionKind::Type);
    assert_eq!(receipt.typed_field, Some(TypedFieldReading::new(Some("GRU".to_owned()), false, false)));
    assert_eq!(input_events(&fixture), ["element:type"]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_type_into_a_secure_field_never_echoes_its_content() {
    let fixture = make_fixture(Some("•••"), PerceptionRole::SecureTextField);
    let receipt = perform(&fixture, "type-secure", type_request(short_completion())).await;
    let echo = receipt.typed_field.unwrap();
    assert!(echo.secure);
    assert_eq!(echo.value, None);
    fixture.runtime.shutdown().await;
}

// The action never reads the field on its own: with nothing read after the keys there is no echo,
// so a dispatch costs no read and judges nothing.
#[tokio::test]
async fn a_dispatch_only_type_or_fill_has_no_read_to_echo() {
    for fill in [true, false] {
        let fixture = make_fixture(Some("GRU"), PerceptionRole::TextField);
        let request = if fill {
            fill_request("GRU", InputCompletionPolicy::dispatch())
        } else {
            type_request(InputCompletionPolicy::dispatch())
        };
        let receipt = perform(&fixture, "dispatch-no-echo", request).await;
        assert_eq!(receipt.typed_field, None, "fill: {fill}");
        fixture.runtime.shutdown().await;
    }
}
