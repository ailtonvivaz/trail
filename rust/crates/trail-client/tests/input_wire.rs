//! Input, scroll and waits as they cross the wire, and what the client makes of the answers.

use crate::support;

use serde_json::{Value, json};
use support::input::*;
use support::{FakeDaemon, failure, metadata};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::{InputOptions, TrailClient, TrailClientErrorCode as Code};
use trail_client_models::{
    ActionReceipt, CompletionOptions, ElementInputAction, ElementQuery, ElementQuerySource, ElementWaitCondition,
    ElementWaitState, ElementWaitUntil, InputAction, InputActionKind, InputCompletionPolicy, InputDuration, InputKey,
    InputKeyModifier, InputResolutionMethod, InputScope, NormalizedPoint, PerceptionFormat, PhysicalInputAction,
    ScrollDirection, ScrollOptions, ScrollRequest, SynchronizationBrief, SynchronizationMode, SynchronizationSignal,
    SynchronizationTerminal, TypedFieldReading, VisualObservationReference, synchronization_result,
};

async fn answering(status: u16, answer: Value) -> FakeDaemon {
    FakeDaemon::start(move |_, _| (status, answer.clone())).await
}

fn named(daemon: &FakeDaemon, kind: ClientKind, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = kind;
    client.client_instance_id = instance.to_owned();
    client
}

fn options(completion: InputCompletionPolicy) -> InputOptions {
    InputOptions { action_id: Some(INPUT_ACTION.to_owned()), completion, ..InputOptions::default() }
}

fn dispatch() -> InputOptions {
    options(InputCompletionPolicy::dispatch())
}

fn policy(mode: SynchronizationMode, change: impl FnOnce(&mut CompletionOptions)) -> InputCompletionPolicy {
    let mut options = CompletionOptions::new(mode);
    change(&mut options);
    InputCompletionPolicy::new(options).unwrap()
}

fn bounded(options: &mut CompletionOptions) {
    options.timeout_milliseconds = 2_000;
    options.poll_interval_milliseconds = 50;
    options.quiet_window_milliseconds = 200;
}

#[test]
fn public_value_types_check_their_invariants_while_decoding() {
    assert!(serde_json::from_str::<NormalizedPoint>(r#"{"x":1.1,"y":0.5}"#).is_err());
    assert!(serde_json::from_str::<InputDuration>(r#"{"milliseconds":10001}"#).is_err());
    assert!(serde_json::from_str::<ElementQuery>(r#"{"index":0}"#).is_err());
    let legacy: InputCompletionPolicy = serde_json::from_str(
        r#"{"mode":"change","timeoutMilliseconds":500,"pollIntervalMilliseconds":10,"quietWindowMilliseconds":20}"#,
    )
    .unwrap();
    assert_eq!(legacy.signal, SynchronizationSignal::Semantic);
    assert_eq!(legacy.visual_difference_threshold_permille, 20);
}

#[test]
fn every_public_input_variant_maps_to_one_exact_wire_union_case() {
    use trail_api::InputAction as Wire;
    let point = NormalizedPoint::new(0.25, 0.75).unwrap();
    let end = NormalizedPoint::new(0.75, 0.25).unwrap();
    let short = InputDuration::new(300).unwrap();
    let long = InputDuration::new(650).unwrap();
    let query = identified("continue");
    let physical = |action| Wire::from(&InputAction::Physical(action));
    let element = |action| Wire::from(&InputAction::Element(action));
    let text = || "Trail 👣".to_owned();

    assert!(matches!(physical(PhysicalInputAction::Tap { point }), Wire::PhysicalTapAction(_)));
    let tap = ElementInputAction::Tap { application: application(), query: query.clone() };
    assert!(matches!(element(tap), Wire::ElementTapAction(_)));
    assert!(matches!(physical(PhysicalInputAction::DoubleTap { point }), Wire::PhysicalDoubleTapAction(_)));
    let double_tap = ElementInputAction::DoubleTap { application: application(), query: query.clone() };
    assert!(matches!(element(double_tap), Wire::ElementDoubleTapAction(_)));
    let long_press = PhysicalInputAction::LongPress { point, duration: long };
    assert!(matches!(physical(long_press), Wire::PhysicalLongPressAction(_)));
    let long_press = ElementInputAction::LongPress { application: application(), query: query.clone(), duration: long };
    assert!(matches!(element(long_press), Wire::ElementLongPressAction(_)));
    let swipe = PhysicalInputAction::Swipe { from: point, to: end, duration: short };
    assert!(matches!(physical(swipe), Wire::PhysicalSwipeAction(_)));
    let drag = PhysicalInputAction::Drag { from: point, to: end, hold_duration: short, move_duration: short };
    assert!(matches!(physical(drag), Wire::PhysicalDragAction(_)));
    let focused = PhysicalInputAction::TypeFocused { text: text() };
    assert!(matches!(physical(focused), Wire::PhysicalTypeAction(_)));
    let typed = ElementInputAction::Type { application: application(), query: query.clone(), text: text() };
    assert!(matches!(element(typed), Wire::ElementTypeAction(_)));
    let fill = ElementInputAction::Fill { application: application(), query: query.clone(), text: text() };
    assert!(matches!(element(fill), Wire::ElementFillAction(_)));
    let clear = ElementInputAction::Fill { application: application(), query, text: String::new() };
    assert!(matches!(element(clear), Wire::ElementFillAction(_)));
    let key = PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: Default::default() };
    assert!(matches!(physical(key), Wire::PhysicalPressKeyAction(_)));
    assert!(matches!(physical(PhysicalInputAction::Home), Wire::PhysicalHomeAction(_)));
    let back = PhysicalInputAction::Back { best_effort: false };
    assert!(matches!(physical(back), Wire::PhysicalBackAction(_)));
}

#[test]
fn a_keys_modifiers_ride_the_wire_in_stable_order_and_a_bare_key_omits_them() {
    let press = |modifiers: &[InputKeyModifier]| {
        let action = InputAction::Physical(PhysicalInputAction::PressKey {
            key: InputKey::Return,
            modifiers: modifiers.iter().copied().collect(),
        });
        serde_json::to_value(trail_api::InputAction::from(&action)).unwrap()
    };
    let chord = press(&[InputKeyModifier::Command, InputKeyModifier::Shift]);
    assert_eq!(chord["modifiers"], json!(["shift", "command"]));
    assert_eq!(press(&[]).get("modifiers"), None);
}

#[tokio::test]
async fn a_scroll_sends_the_whole_request_and_publishes_the_outcome() {
    let daemon = answering(
        200,
        json!({
            "deviceId": INPUT_DEVICE,
            "applicationId": INPUT_APPLICATION,
            "scroll": { "swipes": 4, "direction": "down", "containerId": "node-5", "reachedEnd": false },
            "element": { "until": "actionable", "satisfied": true, "state": "actionable", "candidateCount": 1 },
            "metadata": metadata(),
        }),
    )
    .await;
    let client = named(&daemon, ClientKind::Mcp, "mcp-scroll");
    let request = ScrollRequest::new(ScrollOptions {
        application_id: Some(INPUT_APPLICATION.to_owned()),
        until: Some(ElementWaitCondition::new(valued("Pagar"), ElementWaitUntil::Actionable, None).unwrap()),
        direction: ScrollDirection::Down,
        within: Some(identified("list")),
        max_swipes: 7,
        timeout_milliseconds: 5_000,
        ..ScrollOptions::default()
    })
    .unwrap();

    let result = client.scroll(INPUT_DEVICE, request).await.unwrap();

    assert_eq!(result.scroll.swipes, 4);
    assert_eq!(result.scroll.direction, ScrollDirection::Down);
    assert_eq!(result.scroll.container_id.as_deref(), Some("node-5"));
    let element = result.element.as_ref().unwrap();
    assert_eq!(element.state, ElementWaitState::Actionable);
    assert!(element.satisfied);
    assert_eq!(result.application_id, INPUT_APPLICATION);
    assert_eq!(
        daemon.last_body(),
        json!({
            "deviceId": INPUT_DEVICE,
            "clientKind": "mcp",
            "clientInstanceId": "mcp-scroll",
            "applicationId": INPUT_APPLICATION,
            "until": { "until": "actionable", "query": { "value": "Pagar" } },
            "direction": "down",
            "within": { "accessibilityIdentifier": "list" },
            "maxSwipes": 7,
            "timeoutMs": 5_000,
        })
    );
}

#[tokio::test]
async fn the_agent_scroll_asks_for_the_agent_projection() {
    let daemon = answering(
        200,
        json!({
            "deviceId": INPUT_DEVICE,
            "applicationId": INPUT_APPLICATION,
            "scroll": { "swipes": 4, "direction": "down", "reachedEnd": false },
            "metadata": metadata(),
        }),
    )
    .await;
    let client = named(&daemon, ClientKind::Mcp, "mcp-scroll");
    let request = ScrollRequest::new(ScrollOptions::default()).unwrap();

    client.scroll_agent(INPUT_DEVICE, request).await.unwrap();

    let body = daemon.last_body();
    assert_eq!(body["perceptionProjection"], json!("agent"));
    assert_eq!(body.get("until"), None);
}

fn typed_field(value: Value) -> trail_api::TypedFieldReading {
    serde_json::from_value(value).unwrap()
}

#[test]
fn a_typed_field_echo_maps_and_a_secure_echo_carrying_a_value_is_refused() {
    let echo = TypedFieldReading::try_from(typed_field(json!({ "value": "GRU", "secure": false, "clipped": false })));
    let expected: TypedFieldReading =
        serde_json::from_value(json!({ "value": "GRU", "secure": false, "clipped": false })).unwrap();
    assert_eq!(echo.unwrap(), expected);
    let secure = TypedFieldReading::try_from(typed_field(json!({ "secure": true, "clipped": false }))).unwrap();
    assert!(secure.secure);
    assert_eq!(secure.value, None);
    let leaked = json!({ "value": "hunter2", "secure": true, "clipped": false });
    assert!(TypedFieldReading::try_from(typed_field(leaked)).is_err());
    assert!(TypedFieldReading::try_from(typed_field(json!({ "secure": false, "clipped": true }))).is_err());
}

fn wire_synchronization(value: &Value) -> trail_api::SynchronizationResult {
    serde_json::from_value(value.clone()).unwrap()
}

#[test]
fn a_wait_without_a_completed_read_keeps_provenance_but_shows_no_previous_screen_or_frame() {
    let mut result = synchronization("timedOut");
    result["changed"] = json!(false);
    result["timing"].as_object_mut().unwrap().remove("firstChangeNanoseconds");
    result["observationCount"] = json!(0);
    result["signal"] = json!("semanticAndVisual");
    let mut visual = visual_reference(4, 'b');
    visual["sessionId"] = result["baseline"]["sessionId"].clone();
    result["visualBaseline"] = visual.clone();
    result["terminalVisualObservation"] = visual;

    let wait = synchronization_result(wire_synchronization(&result), None).unwrap();
    assert!(wait.baseline.is_some());
    assert!(wait.visual_baseline.is_some());
    assert_eq!(wait.terminal_snapshot, None);
    assert_eq!(wait.terminal_visual_observation, None);
    assert_eq!(SynchronizationBrief::new(&wait, PerceptionFormat::Compact).screen, None);

    result["observationCount"] = json!(1);
    let read = synchronization_result(wire_synchronization(&result), None).unwrap();
    assert!(read.terminal_snapshot.is_some());
    assert!(read.terminal_visual_observation.is_some());

    result["observationCount"] = json!(0);
    result["terminalSnapshot"]["generation"] = json!(4);
    assert!(synchronization_result(wire_synchronization(&result), None).is_err());
}

#[test]
fn a_directed_tap_can_dismiss_a_system_surface_without_relaxing_wait_provenance() {
    let mut result = synchronization("settled");
    result["terminalSnapshot"]["applicationId"] = json!("com.example.returned");
    let response: trail_api::InputActionResponse =
        serde_json::from_value(tap_receipt(INPUT_ACTION, INPUT_DEVICE, Some(result.clone()))).unwrap();
    let receipt = ActionReceipt::try_from(response).unwrap();
    let snapshot = receipt.synchronization.and_then(|synchronization| synchronization.terminal_snapshot).unwrap();
    assert_eq!(snapshot.application_id, "com.example.returned");
    assert!(synchronization_result(wire_synchronization(&result), None).is_err());
    assert!(synchronization_result(wire_synchronization(&result), Some("com.example.other")).is_err());
    result["terminalSnapshot"]["generation"] = json!(4);
    assert!(synchronization_result(wire_synchronization(&result), Some(INPUT_APPLICATION)).is_err());
}

#[tokio::test]
async fn synchronized_input_and_an_explicit_wait_carry_the_same_typed_policy_and_result() {
    let daemon = FakeDaemon::start(|_, body| {
        if body.get("actionId").is_some() {
            (200, tap_receipt(INPUT_ACTION, INPUT_DEVICE, Some(synchronization("settled"))))
        } else {
            (200, json!({ "result": synchronization("changed"), "metadata": metadata() }))
        }
    })
    .await;
    let client = named(&daemon, ClientKind::Test, "test-r4");
    let policy = policy(SynchronizationMode::Settled, |options| {
        options.application_id = Some(INPUT_APPLICATION.to_owned());
        bounded(options);
    });

    let receipt = client
        .perform_input_action(INPUT_DEVICE, &element_tap(valued("Continue")), options(policy.clone()))
        .await
        .unwrap();
    let synchronized = receipt.synchronization.unwrap();
    assert_eq!(synchronized.terminal, SynchronizationTerminal::Settled);
    assert_eq!(synchronized.observation_count, 3);

    let wait = client
        .wait_for_synchronization(INPUT_DEVICE, Some(INPUT_APPLICATION), policy, synchronized.baseline)
        .await
        .unwrap();
    assert_eq!(wait.synchronization.terminal, SynchronizationTerminal::Changed);
    let snapshot = wait.synchronization.terminal_snapshot.unwrap();
    assert_eq!(snapshot.semantic_fingerprint, repeated('b'));

    let requests = daemon.requests();
    let completion = &requests[0].body["completion"];
    assert_eq!(completion["mode"], json!("settled"));
    assert_eq!(completion["signal"], json!("semantic"));
    assert_eq!(completion["visualDifferenceThresholdPermille"], json!(20));
    assert_eq!(completion["timeoutMilliseconds"], json!(2_000));
    assert_eq!(completion["quietWindowMilliseconds"], json!(200));
    assert_eq!(requests[1].body["policy"]["mode"], json!("settled"));
    assert_eq!(requests[1].body["baseline"]["semanticFingerprint"], json!(repeated('a')));
}

#[tokio::test]
async fn a_settled_wait_with_no_baseline_on_an_already_still_screen_decodes_as_unchanged() {
    let mut still = synchronization("settled");
    still["changed"] = json!(false);
    still["timing"] = json!({ "settleNanoseconds": 300, "totalNanoseconds": 300 });
    let daemon = answering(200, json!({ "result": still, "metadata": metadata() })).await;
    let client = named(&daemon, ClientKind::Test, "test-d2");
    let policy = policy(SynchronizationMode::Settled, |options| {
        options.application_id = Some(INPUT_APPLICATION.to_owned());
    });

    let wait = client.wait_for_synchronization(INPUT_DEVICE, Some(INPUT_APPLICATION), policy, None).await.unwrap();

    assert_eq!(wait.synchronization.terminal, SynchronizationTerminal::Settled);
    assert!(!wait.synchronization.changed);
}

#[tokio::test]
async fn a_visual_wait_crosses_without_a_semantic_application_or_evidence() {
    let daemon = answering(
        200,
        json!({
            "result": {
                "mode": "settled",
                "signal": "visual",
                "terminal": "settled",
                "changed": true,
                "observationCount": 3,
                "visualBaseline": visual_reference(4, 'b'),
                "terminalVisualObservation": visual_reference(5, 'c'),
                "timing": { "firstChangeNanoseconds": 100, "settleNanoseconds": 300, "totalNanoseconds": 300 },
            },
            "metadata": metadata(),
        }),
    )
    .await;
    let client = named(&daemon, ClientKind::Test, "test-r5");
    let baseline: VisualObservationReference = serde_json::from_value(visual_reference(4, 'b')).unwrap();
    let policy = policy(SynchronizationMode::Settled, |options| {
        options.signal = SynchronizationSignal::Visual;
        options.visual_difference_threshold_permille = 42;
        bounded(options);
    });

    let wait = client
        .wait_for_screen(INPUT_DEVICE, None, &policy, None, Some(&baseline), false)
        .await
        .unwrap()
        .synchronization;

    assert_eq!(wait.signal, SynchronizationSignal::Visual);
    assert_eq!(wait.baseline, None);
    assert_eq!(wait.terminal_snapshot, None);
    assert_eq!(wait.visual_baseline, Some(baseline));
    assert_eq!(wait.terminal_visual_observation.map(|observation| observation.sequence), Some(5));
    let body = daemon.last_body();
    assert_eq!(body.get("applicationId"), None);
    assert_eq!(body["policy"]["signal"], json!("visual"));
    assert_eq!(body["policy"]["visualDifferenceThresholdPermille"], json!(42));
    assert_eq!(body.get("baseline"), None);
    assert_eq!(body["visualBaseline"]["sequence"], json!(4));
}

#[tokio::test]
async fn scroll_into_view_is_sent_only_when_asked() {
    let daemon = answering(200, tap_receipt(INPUT_ACTION, INPUT_DEVICE, None)).await;
    let client = named(&daemon, ClientKind::Cli, "cli-r3");
    let action = element_tap(identified("continue"));
    for scroll_into_view in [false, true] {
        let options = InputOptions { scroll_into_view, ..dispatch() };
        client.perform_input_action(INPUT_DEVICE, &action, options).await.unwrap();
    }
    let flags: Vec<Option<Value>> =
        daemon.requests().iter().map(|request| request.body.get("scrollIntoView").cloned()).collect();
    assert_eq!(flags, [None, Some(json!(true))]);
}

#[tokio::test]
async fn input_sends_the_typed_request_and_publishes_a_validated_receipt() {
    let daemon = answering(200, tap_receipt(INPUT_ACTION, INPUT_DEVICE, None)).await;
    let client = named(&daemon, ClientKind::Cli, "cli-r3");

    let receipt =
        client.perform_input_action(INPUT_DEVICE, &element_tap(identified("continue")), dispatch()).await.unwrap();

    assert_eq!(receipt.action_id, INPUT_ACTION);
    assert_eq!(receipt.device_id, INPUT_DEVICE);
    assert_eq!(receipt.kind, InputActionKind::Tap);
    assert_eq!(receipt.scope, InputScope::Element);
    assert_eq!(receipt.resolution.map(|resolution| resolution.method), Some(InputResolutionMethod::LiveResolvedPoint));
    assert_eq!(
        serde_json::to_value(receipt.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
    let body = daemon.last_body();
    assert_eq!(body["deviceId"], json!(INPUT_DEVICE));
    assert_eq!(body["clientKind"], json!("cli"));
    assert_eq!(body["clientInstanceId"], json!("cli-r3"));
    assert_eq!(body["actionId"], json!(INPUT_ACTION));
    assert_eq!(body["completion"]["mode"], json!("dispatch"));
    assert_eq!(body["action"]["scope"], json!("element"));
    assert_eq!(body["action"]["kind"], json!("tap"));
    assert_eq!(body["action"]["application"], json!({ "kind": "identifier", "identifier": INPUT_APPLICATION }));
    assert_eq!(body["action"]["query"], json!({ "accessibilityIdentifier": "continue" }));
}

fn fill(text: &str) -> InputAction {
    InputAction::Element(ElementInputAction::Fill {
        application: application(),
        query: identified("cpf"),
        text: text.to_owned(),
    })
}

#[tokio::test]
async fn a_fill_crosses_with_its_text_even_empty_and_returns_the_field_as_read() {
    let echo = json!({ "value": "123.456.789-09", "secure": false, "clipped": false });
    let daemon = answering(200, fill_receipt(INPUT_ACTION, echo.clone())).await;
    let client = named(&daemon, ClientKind::Mcp, "mcp-fill");

    let receipt = client.perform_input_action(INPUT_DEVICE, &fill(""), dispatch()).await.unwrap();

    assert_eq!(receipt.kind, InputActionKind::Fill);
    assert_eq!(receipt.action.text_utf8_byte_count, Some(11));
    assert_eq!(receipt.typed_field, Some(serde_json::from_value(echo).unwrap()));
    let action = daemon.last_body()["action"].clone();
    assert_eq!(action["kind"], json!("fill"));
    assert_eq!(action["text"], json!(""));
    assert_eq!(action["query"]["accessibilityIdentifier"], json!("cpf"));
}

#[tokio::test]
async fn a_secure_field_is_never_echoed_and_an_echo_of_one_is_refused() {
    let daemon = answering(200, fill_receipt(INPUT_ACTION, json!({ "secure": true, "clipped": false }))).await;
    let client = named(&daemon, ClientKind::Cli, "cli-fill");
    let secure = client.perform_input_action(INPUT_DEVICE, &fill("secret"), dispatch()).await.unwrap();
    let typed = secure.typed_field.unwrap();
    assert_eq!((typed.value, typed.secure), (None, true));

    let leaked = json!({ "value": "secret", "secure": true, "clipped": false });
    let daemon = answering(200, fill_receipt(INPUT_ACTION, leaked)).await;
    let client = named(&daemon, ClientKind::Cli, "cli-fill");
    let error = client.perform_input_action(INPUT_DEVICE, &fill("secret"), dispatch()).await.unwrap_err();
    assert_eq!(error.code, Code::ProtocolMismatch);
}

#[tokio::test]
async fn a_human_device_selector_may_resolve_to_a_canonical_receipt_identity() {
    let canonical = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
    let daemon = answering(200, tap_receipt(INPUT_ACTION, canonical, None)).await;
    let client = named(&daemon, ClientKind::Cli, "cli-selector-test");
    let action = InputAction::Element(ElementInputAction::Tap {
        application: trail_client_models::ApplicationTarget::Foreground,
        query: ElementQuery::new(ElementQuerySource { value: Some("Continue".to_owned()), ..Default::default() })
            .unwrap(),
    });

    let receipt = client.perform_input_action("7219", &action, dispatch()).await.unwrap();

    assert_eq!(receipt.device_id, canonical);
    assert_eq!(daemon.last_body()["deviceId"], json!("7219"));
}

#[tokio::test]
async fn an_unknown_action_outcome_stays_typed_and_is_never_converted_to_success() {
    let mut answer = failure("action_outcome_unknown", "The acknowledgement was lost.");
    answer["error"]["correlationId"] = json!("corr-unknown");
    answer["error"]["details"] = json!([{ "key": "actionId", "value": INPUT_ACTION }]);
    let daemon = answering(502, answer).await;
    let client = named(&daemon, ClientKind::Test, "test-r3");
    let home = InputAction::Physical(PhysicalInputAction::Home);

    let error = client.perform_input_action(INPUT_DEVICE, &home, dispatch()).await.unwrap_err();

    assert_eq!(error.code, Code::ActionOutcomeUnknown);
    assert_eq!(error.correlation_id, "corr-unknown");
    assert_eq!(daemon.requests().len(), 1);
}
