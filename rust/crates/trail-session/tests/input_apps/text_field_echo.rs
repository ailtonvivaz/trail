//! What a type or fill echoes of the field it wrote, the fill input model, and the editor a write
//! may be directed to.

use std::collections::HashMap;
use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, DirectedTextField, ElementGrounding, ElementInputAction, ElementMatchKind,
    ElementQuery, ElementQueryFields, ElementQueryResolver, ElementTarget, ElementTargetSelectors, InputAction,
    InputActionKind, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputResolution,
    InputResolutionMethod, InputScope, PerceptionProvenance, PerceptionRequest, PerceptionRole, PerceptionSnapshot,
    PerceptionSnapshotBuilder, PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenRect,
    SessionClientKind, SessionOperationKind, SynchronizationMode, TypedFieldReading, input_limits,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, FakeSessionStage};

use crate::input_apps::common::{screenshot, short_sleep_runtime, small_geometry};
use crate::input_apps::support::{owner, started_device};

const APPLICATION: &str = "com.example.app";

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

// MARK: Fill input model

const MODEL_ACTION_ID: &str = "00000000-0000-0000-0000-000000000001";

fn query_fields(fields: ElementQueryFields) -> ElementQuery {
    ElementQuery::new(fields).unwrap()
}

fn by_value(value: &str) -> ElementQuery {
    query_fields(ElementQueryFields { value: Some(value.to_owned()), ..ElementQueryFields::default() })
}

fn by_identifier(identifier: &str) -> ElementQuery {
    query_fields(ElementQueryFields {
        accessibility_identifier: Some(identifier.to_owned()),
        ..ElementQueryFields::default()
    })
}

fn model_request(action: ElementInputAction) -> trail_base::TrailResult<InputActionRequest> {
    InputActionRequest::new(
        MODEL_ACTION_ID,
        InputAction::Element(Box::new(action)),
        InputCompletionPolicy::dispatch(),
        false,
        None,
        false,
    )
}

#[test]
fn a_fill_may_be_empty_for_the_clear_but_a_type_may_not() {
    let application = ApplicationTarget::identifier(APPLICATION).unwrap();
    let clear = model_request(ElementInputAction::Fill {
        application: application.clone(),
        query: by_identifier("field"),
        text: String::new(),
    })
    .unwrap();
    let summary = clear.action.summary();
    assert_eq!(summary.kind, InputActionKind::Fill);
    assert_eq!(summary.scope, InputScope::Element);
    assert_eq!(summary.text_utf8_byte_count, Some(0));
    assert!(
        model_request(ElementInputAction::Type {
            application: application.clone(),
            query: by_identifier("field"),
            text: String::new(),
        })
        .is_err()
    );
    assert!(
        model_request(ElementInputAction::Fill {
            application,
            query: by_identifier("field"),
            text: "a".repeat(input_limits::MAXIMUM_TEXT_BYTES + 1),
        })
        .is_err()
    );
}

#[test]
fn the_fill_summary_counts_utf8_bytes() {
    let action = InputAction::Element(Box::new(ElementInputAction::Fill {
        application: ApplicationTarget::Foreground,
        query: by_value("Cidade"),
        text: "São".to_owned(),
    }));
    let summary = action.summary();
    assert_eq!(summary.text_utf8_byte_count, Some(4));
    assert_eq!(summary.query, Some(by_value("Cidade")));
}

// MARK: Fill field relocation

/// How `editors_snapshot` draws its screen; every field defaults to one plain text field.
struct Screen {
    role: PerceptionRole,
    generation: u64,
    application: &'static str,
    truncated: bool,
    container: Option<PerceptionRole>,
}

impl Default for Screen {
    fn default() -> Self {
        Self {
            role: PerceptionRole::TextField,
            generation: 1,
            application: APPLICATION,
            truncated: false,
            container: None,
        }
    }
}

/// A snapshot with one editor per `(identifier, value)`, stacked, inside `screen.container` when
/// there is one.
fn editors_snapshot(fields: &[(Option<&str>, &str)], screen: Screen) -> PerceptionSnapshot {
    let geometry = small_geometry();
    let mut nodes = vec![PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    )];
    if let Some(container) = screen.container {
        let mut group =
            PlatformPerceptionNode::new(1, Some(0), container, "Group", geometry.viewport_in_screen_points, true);
        group.accessibility_identifier = Some("container".to_owned());
        nodes.push(group);
    }
    for (offset, (identifier, value)) in fields.iter().enumerate() {
        let mut node = PlatformPerceptionNode::new(
            nodes.len(),
            Some(if screen.container.is_none() { 0 } else { 1 }),
            screen.role,
            "TextField",
            ScreenRect::new(10.0, 20.0 + offset as f64 * 80.0, 80.0, 44.0).unwrap(),
            true,
        );
        node.accessibility_identifier = identifier.map(str::to_owned);
        node.value = Some((*value).to_owned());
        nodes.push(node);
    }
    let mut observation = PlatformPerceptionObservation::new(screen.application, geometry, nodes);
    observation.truncated = screen.truncated;
    observation.truncation_reason = screen.truncated.then(|| "node_limit".to_owned());
    PerceptionSnapshotBuilder::build(
        observation,
        &PerceptionRequest::new(screen.application).unwrap(),
        PerceptionProvenance {
            snapshot_id: "snapshot-1".to_owned(),
            device_id: DeviceId::new(DeviceNamespace::IosSimulator, "fill").unwrap(),
            session_id: "session-1".to_owned(),
            generation: screen.generation,
            mutation_sequence: 1,
            captured_at_monotonic_nanoseconds: 1,
        },
    )
    .unwrap()
}

fn editors(fields: &[(Option<&str>, &str)]) -> PerceptionSnapshot {
    editors_snapshot(fields, Screen::default())
}

fn in_container(fields: &[(Option<&str>, &str)], container: PerceptionRole) -> PerceptionSnapshot {
    editors_snapshot(fields, Screen { container: Some(container), ..Screen::default() })
}

#[test]
fn an_old_value_may_move_to_another_field_while_the_identified_editor_moves_on_screen() {
    let before = editors(&[(Some("A"), "old"), (Some("B"), "other")]);
    let resolved = ElementQueryResolver::resolve_editor(&by_value("old"), &before).unwrap();
    let field = DirectedTextField::new(&resolved.native_target, &before).unwrap();
    let after = editors(&[(Some("B"), "old"), (Some("A"), "12-34")]);
    let found = field.locate(&after).unwrap();
    assert_eq!(found.accessibility_identifier.as_deref(), Some("A"));
    assert_eq!(TypedFieldReading::of(found), TypedFieldReading::new(Some("12-34".to_owned()), false, false));
}

#[test]
fn an_editor_cannot_be_relocated_across_a_change_in_identity_scope_or_completeness() {
    let before = editors(&[(Some("A"), "old")]);
    let target = ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some("A".to_owned()),
        role: Some(PerceptionRole::TextField),
        ..ElementTargetSelectors::default()
    })
    .unwrap();
    let field = DirectedTextField::new(&target, &before).unwrap();
    for snapshot in [
        editors(&[(Some("B"), "new")]),
        editors_snapshot(&[(Some("B"), "new")], Screen { role: PerceptionRole::SearchField, ..Screen::default() }),
        editors(&[(Some("A"), "new"), (Some("A"), "new")]),
        editors(&[(None, "new")]),
        editors_snapshot(&[(Some("A"), "new")], Screen { role: PerceptionRole::SecureTextField, ..Screen::default() }),
        editors_snapshot(&[(Some("A"), "new")], Screen { generation: 2, ..Screen::default() }),
        editors_snapshot(&[(Some("A"), "new")], Screen { application: "com.example.other", ..Screen::default() }),
        editors_snapshot(&[(Some("A"), "new")], Screen { truncated: true, ..Screen::default() }),
        in_container(&[(Some("A"), "new")], PerceptionRole::Other),
        in_container(&[(Some("A"), "new")], PerceptionRole::ListItem),
    ] {
        assert_eq!(field.locate(&snapshot), None);
    }
}

#[test]
fn neither_an_anonymous_editor_nor_a_recycled_row_key_proves_a_destination() {
    for snapshot in [
        editors(&[(None, "old")]),
        in_container(&[(Some("A"), "old")], PerceptionRole::ListItem),
        in_container(&[(Some("A"), "old")], PerceptionRole::List),
        in_container(&[(Some("A"), "old"), (Some("A"), "other")], PerceptionRole::ListItem),
        in_container(&[(Some("A"), "other"), (Some("A"), "old")], PerceptionRole::ListItem),
    ] {
        let error = ElementQueryResolver::resolve_editor(&by_value("old"), &snapshot)
            .expect_err("The field had no unique identity outside a recyclable row.");
        assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    }
}

#[test]
fn a_field_of_a_screen_that_was_not_read_whole_is_refused_for_that() {
    let mut snapshot = editors(&[(Some("A"), "old")]);
    snapshot.truncated = true;
    let error = ElementQueryResolver::resolve_editor(&by_value("old"), &snapshot).unwrap_err();
    let cause = error.details.iter().find(|detail| detail.key == "cause").map(|detail| detail.value.as_str());
    assert_eq!((error.code, cause), (TrailErrorCode::TargetNotActionable, Some("tree_truncated")));
}

#[test]
fn a_tolerant_text_match_cannot_select_an_editor_for_a_write() {
    let query = by_value("OLD");
    let screen = editors(&[(Some("A"), "old")]);
    assert_eq!(ElementQueryResolver::resolve(&query, &screen).unwrap().matched_by, ElementMatchKind::Tolerant);
    assert!(ElementQueryResolver::resolve_editor(&query, &screen).is_err());
}

#[test]
fn a_named_wrapper_can_direct_text_only_to_a_single_descendant_editor() {
    let query = by_identifier("container");
    let snapshot = in_container(&[(Some("A"), "old")], PerceptionRole::Other);
    let editor = ElementQueryResolver::resolve_editor(&query, &snapshot).unwrap();
    assert_eq!(editor.native_target.accessibility_identifier.as_deref(), Some("A"));
    let ambiguous = in_container(&[(Some("A"), "old"), (Some("B"), "other")], PerceptionRole::Other);
    assert!(ElementQueryResolver::resolve_editor(&query, &ambiguous).is_err());
}

// MARK: Typed field reading

/// The text field `editors_snapshot` reads with `value` and `placeholder`.
fn read_field(value: &str, placeholder: Option<&str>) -> TypedFieldReading {
    let geometry = small_geometry();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut node = PlatformPerceptionNode::new(1, Some(0), PerceptionRole::TextField, "TextField", field_frame(), true);
    node.accessibility_identifier = Some("field".to_owned());
    node.value = Some(value.to_owned());
    node.placeholder = placeholder.map(str::to_owned);
    let snapshot = PerceptionSnapshotBuilder::build(
        PlatformPerceptionObservation::new(APPLICATION, geometry, vec![root, node]),
        &PerceptionRequest::new(APPLICATION).unwrap(),
        PerceptionProvenance {
            snapshot_id: "snapshot-1".to_owned(),
            device_id: DeviceId::new(DeviceNamespace::IosSimulator, "fill").unwrap(),
            session_id: "session-1".to_owned(),
            generation: 1,
            mutation_sequence: 1,
            captured_at_monotonic_nanoseconds: 1,
        },
    )
    .unwrap();
    let field = snapshot.elements.iter().find(|element| element.role == PerceptionRole::TextField).unwrap();
    TypedFieldReading::of(field)
}

#[test]
fn the_echo_reports_a_showing_placeholder_as_empty_and_cuts_a_long_value() {
    assert_eq!(read_field("Search", Some("Search")).value.as_deref(), Some(""));
    let cut = read_field(&"x".repeat(TypedFieldReading::MAXIMUM_CHARACTERS + 10), None);
    assert!(cut.clipped);
    let value = cut.value.unwrap();
    assert_eq!(value.chars().count(), TypedFieldReading::MAXIMUM_CHARACTERS);
    assert_eq!(value.chars().last(), Some('…'));
}
