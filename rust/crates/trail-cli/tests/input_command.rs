//! `trail tap`, `type`, `fill`, the other input verbs and `trail wait`.

use crate::support;

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    ActionReceipt, ActionTiming, ApplicationTarget, DeviceDescriptor, DeviceEnvironment, DeviceList,
    DeviceObservedState, DevicePlatform, ElementInputAction, ElementMatchKind, ElementQuery, ElementQuerySource,
    ElementWaitCondition, ElementWaitOutcome, ElementWaitState, ElementWaitUntil, InputAction, InputActionKind,
    InputActionSummary, InputCompletionPolicy, InputKey, InputKeyModifier, InputLimits, InputOutcome, InputResolution,
    InputResolutionMethod, InputScope, NormalizedPoint, ObservationReference, PerceptionCompactRenderer,
    PerceptionElement, PerceptionProjection, PerceptionQuality, PerceptionRole, PerceptionSnapshot,
    PhysicalInputAction, ResponseMetadata, ScreenGeometry, ScreenOrientation, ScreenPixelSize, ScreenRect,
    SessionReadiness, SynchronizationMode, SynchronizationResult, SynchronizationSignal, SynchronizationTerminal,
    SynchronizationTiming, SynchronizationWaitResult, TrailProtocolVersion, TypedFieldReading,
};

const DEVICE: &str = "ios:explicit";

#[derive(Debug, Clone)]
struct WaitCall {
    device_id: String,
    application_id: Option<String>,
    policy: InputCompletionPolicy,
}

#[derive(Debug, Clone)]
struct ElementWaitCall {
    device_id: String,
    application_id: Option<String>,
    condition: ElementWaitCondition,
    timeout_milliseconds: u64,
    poll_interval_milliseconds: u64,
}

#[derive(Default)]
struct State {
    action: Option<InputAction>,
    completion: Option<InputCompletionPolicy>,
    wait: Option<WaitCall>,
    element_wait: Option<ElementWaitCall>,
    receipt_snapshot: Option<PerceptionSnapshot>,
}

#[derive(Default)]
struct Fake {
    harness: Harness,
    state: Mutex<State>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), state: Mutex::default() }
    }

    fn reading(standard_input: &[u8]) -> Self {
        let mut fake = Self::new();
        fake.harness.standard_input = standard_input.to_vec();
        fake
    }

    fn action(&self) -> Option<InputAction> {
        locked(&self.state).action.clone()
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata(correlation_id: &str) -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: correlation_id.to_owned() }
}

fn wait_result(device_id: &str, application_id: &str) -> SynchronizationWaitResult {
    let fingerprint = "b".repeat(64);
    let frame = ScreenRect { x: 0.0, y: 0.0, width: 390.0, height: 844.0 };
    let snapshot = PerceptionSnapshot {
        snapshot_id: "snapshot-wait".to_owned(),
        projection: PerceptionProjection::Canonical,
        device_id: device_id.to_owned(),
        application_id: application_id.to_owned(),
        geometry: ScreenGeometry {
            viewport_in_screen_points: frame,
            pixel_size: Some(ScreenPixelSize { width: 1170, height: 2532 }),
            scale: 3.0,
            orientation: ScreenOrientation::Portrait,
            device_physical_orientation: Some(trail_client_models::DevicePhysicalOrientation::Portrait),
            display: None,
            corner_radii: None,
        },
        quality: PerceptionQuality::Complete,
        truncated: false,
        truncation_reason: None,
        external_control_hint: None,
        omitted_element_count: 0,
        keyboard_visible: None,
        readiness: None,
        elements: vec![PerceptionElement {
            element_id: "node-0".to_owned(),
            stable_id: format!("stable-{}", "1".repeat(64)),
            parent_element_id: None,
            index: 0,
            depth: 0,
            role: PerceptionRole::Application,
            platform_role: "Application".to_owned(),
            accessibility_identifier: None,
            label: None,
            title: None,
            value: None,
            placeholder: None,
            frame_in_screen_points: frame,
            enabled: true,
            focused: None,
            selected: None,
            heading: None,
            checkable: None,
            checked: None,
            system_owner: None,
            scrollable: None,
            can_scroll_forward: None,
            can_scroll_backward: None,
            clipped_fields: None,
            offscreen: None,
            covered_by: None,
        }],
        offscreen: None,
        presence: None,
        screen_reader: None,
        session_id: "session-wait".to_owned(),
        generation: 4,
        mutation_sequence: 1,
        captured_at_monotonic_nanoseconds: 10,
        semantic_fingerprint: fingerprint,
        metadata: metadata("corr-wait"),
    };
    SynchronizationWaitResult {
        synchronization: SynchronizationResult {
            mode: SynchronizationMode::Change,
            signal: SynchronizationSignal::Semantic,
            terminal: SynchronizationTerminal::Changed,
            changed: true,
            observation_count: 1,
            baseline: Some(ObservationReference {
                snapshot_id: "snapshot-baseline".to_owned(),
                device_id: device_id.to_owned(),
                application_id: application_id.to_owned(),
                session_id: "session-wait".to_owned(),
                generation: 4,
                mutation_sequence: 1,
                semantic_fingerprint: "a".repeat(64),
            }),
            terminal_snapshot: Some(Box::new(snapshot)),
            visual_baseline: None,
            terminal_visual_observation: None,
            timing: SynchronizationTiming {
                first_change_nanoseconds: Some(5),
                settle_nanoseconds: None,
                total_nanoseconds: 5,
            },
            failure_code: None,
            element: None,
        },
        metadata: metadata("corr-wait"),
    }
}

fn kind_and_scope(action: &InputAction) -> (InputActionKind, InputScope) {
    use InputActionKind as Kind;
    match action {
        InputAction::Physical(action) => {
            let kind = match action {
                PhysicalInputAction::Tap { .. } => Kind::Tap,
                PhysicalInputAction::DoubleTap { .. } => Kind::DoubleTap,
                PhysicalInputAction::LongPress { .. } => Kind::LongPress,
                PhysicalInputAction::Swipe { .. } => Kind::Swipe,
                PhysicalInputAction::Drag { .. } => Kind::Drag,
                PhysicalInputAction::TypeFocused { .. } => Kind::Type,
                PhysicalInputAction::PressKey { .. } => Kind::PressKey,
                PhysicalInputAction::Home => Kind::Home,
                PhysicalInputAction::Back { .. } => Kind::Back,
                PhysicalInputAction::AppSwitcher => Kind::AppSwitcher,
                PhysicalInputAction::Shake => Kind::Shake,
                PhysicalInputAction::PressButton { .. } => Kind::PressButton,
                PhysicalInputAction::MultiTouch(_) => Kind::MultiTouch,
            };
            (kind, InputScope::Physical)
        }
        InputAction::Element(action) => {
            let kind = match action {
                ElementInputAction::Tap { .. } => Kind::Tap,
                ElementInputAction::DoubleTap { .. } => Kind::DoubleTap,
                ElementInputAction::LongPress { .. } => Kind::LongPress,
                ElementInputAction::Type { .. } => Kind::Type,
                ElementInputAction::Fill { .. } => Kind::Fill,
                ElementInputAction::MultiTouch { .. } => Kind::MultiTouch,
            };
            (kind, InputScope::Element)
        }
    }
}

fn receipt(device_id: &str, action: &InputAction, synchronization: Option<SynchronizationResult>) -> ActionReceipt {
    let (kind, scope) = kind_and_scope(action);
    let typed_field = match action {
        InputAction::Element(ElementInputAction::Fill { text, .. }) => {
            Some(TypedFieldReading { value: Some(text.clone()), secure: false, clipped: false })
        }
        _ => None,
    };
    let method = if scope == InputScope::Physical {
        InputResolutionMethod::ExplicitPoint
    } else {
        InputResolutionMethod::NativeElement
    };
    ActionReceipt {
        action_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee".to_owned(),
        device_id: device_id.to_owned(),
        session_id: "session-cli-input".to_owned(),
        generation: 4,
        sequence: 7,
        kind,
        scope,
        outcome: InputOutcome::Performed,
        action: InputActionSummary::new(kind, scope),
        resolution: Some(InputResolution {
            method,
            point: None,
            end_point: None,
            frame_in_screen_points: None,
            geometry: None,
            matched_by: None,
        }),
        timing: ActionTiming {
            queue_nanoseconds: 1,
            resolution_nanoseconds: 2,
            dispatch_nanoseconds: 3,
            total_nanoseconds: 6,
        },
        synchronization,
        typed_field,
        scroll: None,
        screen_reader: None,
        metadata: metadata("corr-input"),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.harness.record("devices");
        Ok(DeviceList {
            devices: vec![DeviceDescriptor {
                device_id: DEVICE.to_owned(),
                reference: "ios-exp".to_owned(),
                platform: DevicePlatform::Ios,
                environment: DeviceEnvironment::Simulator,
                name: "Input iPhone".to_owned(),
                runtime: "iOS Test".to_owned(),
                hardware_model: None,
                model_name: None,
                manufacturer: None,
                observed_state: DeviceObservedState::Started,
                boot_identity: Some("boot-cli-input".to_owned()),
                session_readiness: SessionReadiness::Ready,
                diagnostic: None,
                screen_reader: None,
                physical_connection: None,
                observed_monotonic_nanoseconds: 1,
                holder: None,
                presence: None,
                is_known: false,
                last_seen_milliseconds: None,
                last_transport: None,
                display_state: None,
                usage: None,
            }],
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata("corr-devices"),
        })
    }

    async fn perform_input(
        &self,
        device_id: &str,
        action: InputAction,
        completion: InputCompletionPolicy,
        _scroll_into_view: bool,
        _expect_screen_reader: Option<trail_api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        self.harness.record(format!("input:{device_id}"));
        let device_id = if device_id == "@started" { DEVICE } else { device_id };
        let synchronization = (completion.mode != SynchronizationMode::Dispatch)
            .then(|| wait_result(device_id, "app.example").synchronization);
        let answer = receipt(device_id, &action, synchronization.clone());
        let mut state = locked(&self.state);
        state.receipt_snapshot = synchronization.and_then(|result| result.terminal_snapshot).map(|boxed| *boxed);
        state.action = Some(action);
        state.completion = Some(completion);
        Ok(answer)
    }

    async fn wait_for_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        completion: InputCompletionPolicy,
        _after: Option<ObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.harness.record(format!("wait:{device_id}"));
        locked(&self.state).wait = Some(WaitCall {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            policy: completion,
        });
        Ok(wait_result(device_id, application_id.unwrap_or("app.example")))
    }

    async fn wait_for_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.harness.record(format!("waitElement:{device_id}"));
        let until = condition.until;
        locked(&self.state).element_wait = Some(ElementWaitCall {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
        });
        Ok(SynchronizationWaitResult {
            synchronization: SynchronizationResult {
                mode: SynchronizationMode::Element,
                signal: SynchronizationSignal::Semantic,
                terminal: SynchronizationTerminal::Satisfied,
                changed: false,
                observation_count: 1,
                baseline: None,
                terminal_snapshot: None,
                visual_baseline: None,
                terminal_visual_observation: None,
                timing: SynchronizationTiming {
                    first_change_nanoseconds: None,
                    settle_nanoseconds: None,
                    total_nanoseconds: 1,
                },
                failure_code: None,
                element: Some(ElementWaitOutcome {
                    until,
                    satisfied: true,
                    state: ElementWaitState::Present,
                    matched_by: Some(ElementMatchKind::Exact),
                    text_matched_by: None,
                    candidate_count: 1,
                    element: None,
                    covered_by: None,
                    system_owner: None,
                }),
            },
            metadata: metadata("corr-element"),
        })
    }
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn query(source: ElementQuerySource) -> ElementQuery {
    ElementQuery::new(source).unwrap()
}

fn identified(identifier: &str) -> ElementQuery {
    query(ElementQuerySource { accessibility_identifier: Some(identifier.to_owned()), ..Default::default() })
}

fn keys(value: &Value) -> Vec<&str> {
    let mut keys: Vec<&str> = value.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort_unstable();
    keys
}

#[tokio::test]
async fn physical_tap_uses_the_shared_device_precedence_and_prints_receipt_provenance() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["tap", "--at", "0.25,0.75", "--device", DEVICE]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [format!("input:{DEVICE}")]);
    assert_eq!(fake.action(), Some(InputAction::Physical(PhysicalInputAction::Tap { point: point(0.25, 0.75) })));
    // Brief by default: the verdict alone, no ids.
    assert_eq!(fake.harness.output(), "tap performed\n");
    assert_eq!(fake.harness.errors(), "");
}

const WAITING_TAP: [&str; 9] =
    ["tap", "--at", "0.5,0.5", "--device", DEVICE, "--completion", "change", "--app", "app.example"];

#[tokio::test]
async fn a_tap_that_waits_prints_the_verdict_and_the_screen_exactly_as_trail_snapshot_does() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &WAITING_TAP).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert_eq!(output, "tap performed · changed\napp.example\ne0 application\n");
    for removed in ["Session:", "Sequence:", "Action ID:", "Resolution:", "Synchronization:"] {
        assert!(!output.contains(removed), "{removed}");
    }
    // The same lines `trail snapshot` prints for this snapshot.
    let snapshot = locked(&fake.state).receipt_snapshot.clone().unwrap();
    assert!(output.ends_with(&format!("{}\n", PerceptionCompactRenderer::text(&snapshot))));
}

#[tokio::test]
async fn a_tap_that_waits_answers_json_with_the_action_brief_as_data() {
    let fake = Fake::new();
    let mut arguments = WAITING_TAP.to_vec();
    arguments.push("--json");
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["schemaVersion"], json!(1));
    assert_eq!(envelope["command"], json!("tap"));
    assert_eq!(envelope["status"], json!("success"));
    let data = &envelope["data"];
    assert_eq!(keys(data), ["changed", "outcome", "screen", "terminal"]);
    assert_eq!(data["outcome"], json!("performed"));
    assert_eq!(data["terminal"], json!("changed"));
    assert_eq!(data["screen"]["app"], json!("app.example"));
}

#[tokio::test]
async fn detail_is_refused() {
    let fake = Fake::new();
    let arguments = ["tap", "--at", "0.5,0.5", "--device", DEVICE, "--detail", "full"];
    assert_ne!(run(&fake, &arguments).await, 0);
}

#[tokio::test]
async fn element_type_reads_exact_utf8_stdin_and_emits_one_stable_json_receipt() {
    let fake = Fake::reading("Trail 👣\n".as_bytes());
    let arguments = ["type", "--stdin", "--app", "app.example", "--id", "email", "--role", "textField", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let expected = InputAction::Element(ElementInputAction::Type {
        application: ApplicationTarget::Identifier("app.example".to_owned()),
        query: query(ElementQuerySource {
            accessibility_identifier: Some("email".to_owned()),
            role: Some(PerceptionRole::TextField),
            ..Default::default()
        }),
        text: "Trail 👣\n".to_owned(),
    });
    assert_eq!(fake.action(), Some(expected));
    let envelope = fake.harness.json();
    assert_eq!(envelope["schemaVersion"], json!(1));
    assert_eq!(envelope["command"], json!("type"));
    assert_eq!(envelope["data"]["outcome"], json!("performed"));
    assert_eq!(envelope["data"].get("actionId"), None);
    assert_eq!(fake.harness.output().lines().count(), 1);
}

#[tokio::test]
async fn fill_replaces_the_value_and_prints_what_the_field_holds_as_read() {
    let fake = Fake::new();
    let arguments = ["fill", "GRU", "--id", "city", "--app", "app.example"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let expected = InputAction::Element(ElementInputAction::Fill {
        application: ApplicationTarget::Identifier("app.example".to_owned()),
        query: identified("city"),
        text: "GRU".to_owned(),
    });
    assert_eq!(fake.action(), Some(expected));
    assert_eq!(fake.harness.output(), "fill performed · field \"GRU\"\n");
}

#[tokio::test]
async fn clear_is_a_fill_with_no_text_and_fill_accepts_empty_stdin_as_a_clear() {
    let cleared = Fake::new();
    assert_eq!(run(&cleared, &["clear-text", "--id", "city", "--json"]).await, 0, "{}", cleared.harness.errors());
    let expected = InputAction::Element(ElementInputAction::Fill {
        application: ApplicationTarget::Foreground,
        query: identified("city"),
        text: String::new(),
    });
    assert_eq!(cleared.action(), Some(expected));

    let fake = Fake::reading(b"");
    assert_eq!(run(&fake, &["fill", "--stdin", "--id", "city", "--json"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.action(), cleared.action());
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("fill"));
    assert_eq!(envelope["data"]["field"]["value"], json!(""));
}

#[tokio::test]
async fn with_stdin_the_only_argument_names_the_element() {
    for command in ["type", "fill"] {
        let fake = Fake::reading(b"Ada Lovelace");
        let arguments = [command, "--stdin", "Email", "--role", "textField"];
        assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
        let application = ApplicationTarget::Foreground;
        let query = query(ElementQuerySource {
            value: Some("Email".to_owned()),
            role: Some(PerceptionRole::TextField),
            ..Default::default()
        });
        let text = "Ada Lovelace".to_owned();
        let expected = if command == "type" {
            ElementInputAction::Type { application, query, text }
        } else {
            ElementInputAction::Fill { application, query, text }
        };
        assert_eq!(fake.action(), Some(InputAction::Element(expected)), "{command}");
    }
}

#[tokio::test]
async fn with_stdin_a_text_argument_beside_the_element_is_refused_with_the_right_form() {
    for command in ["type", "fill"] {
        for element in [&["Email"][..], &["--id", "email"], &["--label", "Email"]] {
            let fake = Fake::reading(b"Ada Lovelace");
            let mut arguments = vec![command, "Ada Lovelace"];
            arguments.extend_from_slice(element);
            arguments.push("--stdin");
            assert_ne!(run(&fake, &arguments).await, 0, "{arguments:?}");
            assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{arguments:?}");
            let errors = fake.harness.errors();
            assert!(errors.contains(&format!("trail {command} --stdin <element>")), "{errors}");
        }
    }
}

#[tokio::test]
async fn type_rejects_mixed_or_oversized_sources_before_discovering_a_device() {
    let mixed = Fake::reading(b"stdin");
    assert_ne!(run(&mixed, &["type", "argument", "--stdin", "--focused"]).await, 0);
    assert_eq!(mixed.harness.calls(), Vec::<String>::new());

    let oversized = Fake::reading(&vec![b'A'; InputLimits::MAXIMUM_TEXT_BYTES + 1]);
    assert_ne!(run(&oversized, &["type", "--stdin", "--focused"]).await, 0);
    assert_eq!(oversized.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn point_and_element_selectors_are_mutually_exclusive() {
    let fake = Fake::new();
    let arguments = ["tap", "--at", "0.5,0.5", "--app", "app.example", "--id", "button"];
    assert_ne!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn device_wide_controls_dispatch_the_matching_public_physical_action() {
    for (command, action, kind) in [
        ("app-switcher", PhysicalInputAction::AppSwitcher, "appSwitcher"),
        ("shake", PhysicalInputAction::Shake, "shake"),
    ] {
        let fake = Fake::new();
        assert_eq!(run(&fake, &[command, "--device", DEVICE]).await, 0, "{}", fake.harness.errors());
        assert_eq!(fake.harness.calls(), [format!("input:{DEVICE}")]);
        assert_eq!(fake.action(), Some(InputAction::Physical(action)));
        let mode = locked(&fake.state).completion.as_ref().map(|policy| policy.mode);
        assert_eq!(mode, Some(SynchronizationMode::Dispatch));
        assert_eq!(fake.harness.output(), format!("{kind} performed\n"));
        assert_eq!(fake.harness.errors(), "");
    }
}

#[tokio::test]
async fn every_input_leaf_transports_one_shared_synchronization_policy() {
    let fake = Fake::new();
    let arguments = [
        "swipe",
        "--from",
        "0.5,0.8",
        "--to",
        "0.5,0.2",
        "--app",
        "app.example",
        "--completion",
        "settled",
        "--timeout-ms",
        "1200",
        "--poll-ms",
        "40",
        "--quiet-ms",
        "180",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let completion = locked(&fake.state).completion.clone().unwrap();
    assert_eq!(completion.mode, SynchronizationMode::Settled);
    assert_eq!(completion.application_id.as_deref(), Some("app.example"));
    assert_eq!(completion.timeout_milliseconds, 1_200);
    assert_eq!(completion.poll_interval_milliseconds, 40);
    assert_eq!(completion.quiet_window_milliseconds, 180);
}

#[tokio::test]
async fn implicit_waits_leave_the_application_for_the_runtime() {
    for arguments in [&["wait", "screen-change"][..], &["wait", "settled"], &["wait", "element", "appears", "Search"]] {
        let fake = Fake::new();
        assert_eq!(run(&fake, arguments).await, 0, "{}", fake.harness.errors());
        let state = locked(&fake.state);
        if arguments[1] == "element" {
            assert_eq!(state.element_wait.as_ref().unwrap().application_id, None);
        } else {
            let call = state.wait.as_ref().unwrap();
            assert_eq!(call.application_id, None);
            assert_eq!(call.policy.application_id, None);
        }
    }
}

#[tokio::test]
async fn explicit_wait_transports_policy_and_prints_the_runtime_terminal() {
    let fake = Fake::new();
    let arguments =
        ["wait", "screen-change", "--app", "app.example", "--device", DEVICE, "--timeout-ms", "900", "--poll-ms", "30"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let call = locked(&fake.state).wait.clone().unwrap();
    assert_eq!(call.device_id, DEVICE);
    assert_eq!(call.application_id.as_deref(), Some("app.example"));
    assert_eq!(call.policy.mode, SynchronizationMode::Change);
    assert_eq!(call.policy.timeout_milliseconds, 900);
    assert_eq!(call.policy.poll_interval_milliseconds, 30);
    assert_eq!(fake.harness.output(), "wait changed\napp.example\ne0 application\n");
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn wait_screen_change_json_data_is_the_synchronization_brief() {
    let fake = Fake::new();
    let arguments = ["wait", "screen-change", "--app", "app.example", "--device", DEVICE, "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let data = fake.harness.json()["data"].clone();
    assert_eq!(keys(&data), ["changed", "screen", "terminal"]);
    assert_eq!(data["terminal"], json!("changed"));
}

#[tokio::test]
async fn wait_settled_prints_its_verdict_and_the_screen_and_json_data_is_the_brief() {
    let fake = Fake::new();
    let arguments = ["wait", "settled", "--app", "app.example", "--device", DEVICE, "--quiet-ms", "150"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let call = locked(&fake.state).wait.clone().unwrap();
    assert_eq!(call.policy.mode, SynchronizationMode::Settled);
    assert_eq!(call.policy.quiet_window_milliseconds, 150);
    // The fake's wait ended `changed`; the verdict names the terminal the runtime gave.
    assert_eq!(fake.harness.output(), "wait changed\napp.example\ne0 application\n");

    let fake = Fake::new();
    let arguments = ["wait", "settled", "--app", "app.example", "--device", DEVICE, "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("wait.settled"));
    assert_eq!(keys(&envelope["data"]), ["changed", "screen", "terminal"]);
}

#[tokio::test]
async fn wait_element_transports_the_query_of_trail_tap_and_the_condition() {
    let fake = Fake::new();
    let arguments = [
        "wait",
        "element",
        "has-text",
        "Total",
        "--role",
        "text",
        "--text",
        "R$ 10",
        "--app",
        "app.example",
        "--device",
        DEVICE,
        "--timeout-ms",
        "900",
        "--poll-ms",
        "30",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let call = locked(&fake.state).element_wait.clone().unwrap();
    assert_eq!(call.device_id, DEVICE);
    assert_eq!(call.application_id.as_deref(), Some("app.example"));
    assert_eq!(call.condition.until, ElementWaitUntil::HasText);
    assert_eq!(call.condition.text.as_deref(), Some("R$ 10"));
    assert_eq!(call.condition.query.value.as_deref(), Some("Total"));
    assert_eq!(call.condition.query.role, Some(PerceptionRole::Text));
    assert_eq!((call.timeout_milliseconds, call.poll_interval_milliseconds), (900, 30));
    assert_eq!(fake.harness.output(), "element wait satisfied · present\n");
}

#[tokio::test]
async fn wait_element_refuses_an_unknown_condition_and_text_outside_has_text() {
    for head in [
        &["wait", "element", "visible", "Go", "--app", "app.example"][..],
        &["wait", "element", "appears", "Go", "--text", "x", "--app", "app.example"],
        &["wait", "element", "has-text", "Go", "--app", "app.example"],
    ] {
        let fake = Fake::new();
        let mut arguments = head.to_vec();
        arguments.extend(["--device", DEVICE, "--json"]);
        assert_ne!(run(&fake, &arguments).await, 0, "{arguments:?}");
        assert!(locked(&fake.state).element_wait.is_none(), "{arguments:?}");
    }
}

#[tokio::test]
async fn press_key_repeats_modifier_and_mirrors_the_mcp_modifiers_parameter() {
    let press = |modifiers: &[InputKeyModifier]| {
        InputAction::Physical(PhysicalInputAction::PressKey {
            key: InputKey::Return,
            modifiers: modifiers.iter().copied().collect(),
        })
    };
    let held = Fake::new();
    let arguments = ["press-key", "return", "--modifier", "shift", "--modifier", "command", "--device", DEVICE];
    assert_eq!(run(&held, &arguments).await, 0, "{}", held.harness.errors());
    assert_eq!(held.action(), Some(press(&[InputKeyModifier::Shift, InputKeyModifier::Command])));

    let bare = Fake::new();
    assert_eq!(run(&bare, &["press-key", "return", "--device", DEVICE]).await, 0);
    assert_eq!(bare.action(), Some(press(&[])));

    let refused = Fake::new();
    let arguments = ["press-key", "return", "--modifier", "meta", "--device", DEVICE, "--json"];
    assert_ne!(run(&refused, &arguments).await, 0);
    assert_eq!(refused.action(), None);
}

#[test]
fn every_input_leaf_remains_parseable_with_its_deliberate_syntax() {
    let lines: [&[&str]; 16] = [
        &["tap", "--at", "0.5,0.5"],
        &["double-tap", "Continue", "--app", "app.example"],
        &["long-press", "--at", "0.5,0.5", "--duration-ms", "800"],
        &["swipe", "--from", "0.5,0.8", "--to", "0.5,0.2"],
        &["drag", "--from", "0.2,0.5", "--to", "0.8,0.5"],
        &["type", "hello", "--focused"],
        &["fill", "GRU", "Origem", "--app", "app.example"],
        &["fill", "--stdin", "--id", "city"],
        &["clear-text", "--id", "city"],
        &["press-key", "return"],
        &["press-key", "return", "--modifier", "shift", "--modifier", "control"],
        &["home"],
        &["back"],
        &["back", "--best-effort"],
        &["app-switcher"],
        &["shake"],
    ];
    for line in lines {
        assert!(parsed(line).is_ok(), "{line:?}");
    }
}
