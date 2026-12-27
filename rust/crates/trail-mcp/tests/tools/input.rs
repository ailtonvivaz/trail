//! The input verbs: `tap`, `fill`, `swipe` and the rest.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client_models::*;

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};
use crate::tools::fixtures;

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const ENVIRONMENT_DEVICE: &str = "ios-simulator:environment";
const APPLICATION: &str = "com.example.Sample";
const ACTION: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

fn receipt_wire() -> Value {
    json!({
        "actionId": ACTION,
        "deviceId": DEVICE,
        "sessionId": "session-input",
        "generation": 1,
        "sequence": 2,
        "kind": "home",
        "scope": "physical",
        "outcome": "performed",
        "action": { "kind": "home", "scope": "physical" },
        "timing": {
            "queueNanoseconds": 1,
            "resolutionNanoseconds": 2,
            "dispatchNanoseconds": 3,
            "totalNanoseconds": 6,
        },
        "metadata": metadata(),
    })
}

/// A receipt with every optional populated, so the schema must accept each field the model encodes.
fn full_receipt_wire() -> Value {
    let mut receipt = receipt_wire();
    receipt["kind"] = json!("drag");
    receipt["scope"] = json!("element");
    receipt["action"] = json!({
        "kind": "drag",
        "scope": "element",
        "application": { "kind": "identifier", "identifier": APPLICATION },
        "query": { "role": "button", "index": 1 },
        "point": { "x": 0.25, "y": 0.75 },
        "endPoint": { "x": 0.5, "y": 0.5 },
        "durationMilliseconds": 300,
        "holdDurationMilliseconds": 250,
        "key": "return",
        "textUTF8ByteCount": 5,
    });
    receipt["resolution"] = json!({
        "method": "nativeElement",
        "point": { "x": 0.25, "y": 0.75 },
        "endPoint": { "x": 0.5, "y": 0.5 },
        "frameInScreenPoints": { "x": 10, "y": 20, "width": 100, "height": 44 },
        "geometry": fixtures::full_geometry(),
    });
    receipt["synchronization"] = fixtures::full_synchronization_wire(DEVICE, APPLICATION);
    receipt["typedField"] = json!({ "value": "123.456.789-09", "secure": false, "clipped": false });
    receipt["screenReader"] = json!({
        "enabled": true,
        "reader": "talkBack",
        "variant": "samsung",
        "installedVariants": ["samsung", "google"],
    });
    receipt
}

fn answering(receipt: Value) -> Arc<FakeDaemon> {
    let receipt: ActionReceipt = model(receipt);
    FakeDaemon::new(Handlers { perform_input: Some(Box::new(move |_| Ok(receipt.clone()))), ..Handlers::default() })
}

fn dispatched(device: &str, action: InputAction) -> Invocation {
    Invocation::PerformInput {
        device_id: device.into(),
        action,
        action_id: None,
        completion: InputCompletionPolicy::dispatch(),
        scroll_into_view: false,
    }
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn duration(milliseconds: u64) -> InputDuration {
    InputDuration::new(milliseconds).unwrap()
}

fn query(value: Value) -> ElementQuery {
    model(value)
}

fn element_fill(application: ApplicationTarget, query_wire: Value, text: &str) -> InputAction {
    InputAction::Element(ElementInputAction::Fill { application, query: query(query_wire), text: text.into() })
}

/// The tool, its arguments and the action the daemon must receive.
fn variants() -> Vec<(&'static str, Value, InputAction)> {
    use ElementInputAction as E;
    use InputAction::{Element, Physical};
    use PhysicalInputAction as P;
    let at = json!({ "x": 0.25, "y": 0.75 });
    let end = json!({ "x": 0.75, "y": 0.25 });
    let explicit = json!({ "kind": "identifier", "identifier": APPLICATION });
    let identifier = json!({ "accessibilityIdentifier": "continue" });
    let application = || ApplicationTarget::identifier(APPLICATION).unwrap();
    let value_query = || query(json!({ "value": "Continue" }));
    let (from, to) = (point(0.25, 0.75), point(0.75, 0.25));
    vec![
        ("tap", json!({ "point": at }), Physical(P::Tap { point: from })),
        ("double_tap", json!({ "point": at }), Physical(P::DoubleTap { point: from })),
        (
            "long_press",
            json!({ "point": at, "durationMilliseconds": 650 }),
            Physical(P::LongPress { point: from, duration: duration(650) }),
        ),
        (
            "swipe",
            json!({ "from": at, "to": end, "durationMilliseconds": 300 }),
            Physical(P::Swipe { from, to, duration: duration(300) }),
        ),
        (
            "drag",
            json!({ "from": at, "to": end, "holdDurationMilliseconds": 300, "moveDurationMilliseconds": 400 }),
            Physical(P::Drag { from, to, hold_duration: duration(300), move_duration: duration(400) }),
        ),
        ("type_text", json!({ "text": "Trail 👣" }), Physical(P::TypeFocused { text: "Trail 👣".into() })),
        (
            "press_key",
            json!({ "key": "return" }),
            Physical(P::PressKey { key: InputKey::Return, modifiers: Default::default() }),
        ),
        ("go_home", json!({}), Physical(P::Home)),
        (
            "tap",
            json!({ "query": { "value": "Continue" } }),
            Element(E::Tap { application: ApplicationTarget::Foreground, query: value_query() }),
        ),
        (
            "double_tap",
            json!({ "application": explicit, "query": identifier }),
            Element(E::DoubleTap { application: application(), query: query(identifier.clone()) }),
        ),
        (
            "long_press",
            json!({
                "application": { "kind": "foreground" },
                "query": { "role": "button", "index": 1 },
                "durationMilliseconds": 650,
            }),
            Element(E::LongPress {
                application: ApplicationTarget::Foreground,
                query: query(json!({ "role": "button", "index": 1 })),
                duration: duration(650),
            }),
        ),
        (
            "type_text",
            json!({ "application": explicit, "query": { "value": "Continue" }, "text": "Trail 👣" }),
            Element(E::Type { application: application(), query: value_query(), text: "Trail 👣".into() }),
        ),
        (
            "fill",
            json!({ "application": explicit, "query": identifier, "text": "123.456.789-09" }),
            element_fill(application(), identifier.clone(), "123.456.789-09"),
        ),
        ("go_back", json!({ "bestEffort": true }), Physical(P::Back { best_effort: true })),
        ("open_app_switcher", json!({}), Physical(P::AppSwitcher)),
        ("shake", json!({}), Physical(P::Shake)),
        (
            "press_button",
            json!({ "button": "volumeUp", "holdMilliseconds": 650 }),
            Physical(P::PressButton { button: HardwareButton::VolumeUp, hold: duration(650) }),
        ),
    ]
}

fn with_device(mut arguments: Value) -> Value {
    arguments["deviceId"] = json!(DEVICE);
    arguments
}

#[tokio::test]
async fn maps_every_public_input_variant() {
    for (name, arguments, action) in variants() {
        let daemon = answering(receipt_wire());
        let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT_DEVICE)).await;
        let result = server.call(name, with_device(arguments)).await;
        // The default is the brief: the verdict only, with no ids.
        assert_eq!(result.output(), &json!({ "outcome": "performed" }), "{name}");
        assert_eq!(daemon.invocations(), [dispatched(DEVICE, action)], "{name}");
    }
}

#[tokio::test]
async fn press_key_carries_modifiers_into_the_action() {
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    server.call("press_key", json!({ "key": "return", "modifiers": ["shift", "command"] })).await.output();
    assert_eq!(
        daemon.invocations(),
        [dispatched(
            DEVICE,
            InputAction::Physical(PhysicalInputAction::PressKey {
                key: InputKey::Return,
                modifiers: [InputKeyModifier::Shift, InputKeyModifier::Command].into_iter().collect(),
            })
        )]
    );

    let schema = tool("press_key").input_schema;
    let modifiers = &schema["properties"]["modifiers"];
    assert_eq!(modifiers["items"]["enum"], json!(["shift", "control", "option", "command"]));
    assert_eq!(modifiers["maxItems"], 4);
    assert!(schema.to_string().len() <= 5 * 1_024);

    server.call("press_key", json!({ "key": "return", "modifiers": ["meta"] })).await.refusal();
}

#[tokio::test]
async fn a_gesture_without_durations_takes_the_command_lines_defaults() {
    let from = json!({ "x": 0.5, "y": 0.8 });
    let to = json!({ "x": 0.5, "y": 0.4 });
    let cases = [
        (
            "swipe",
            json!({ "from": from, "to": to }),
            PhysicalInputAction::Swipe {
                from: point(0.5, 0.8),
                to: point(0.5, 0.4),
                duration: duration(InputDefaults::SWIPE_MILLISECONDS),
            },
        ),
        (
            "long_press",
            json!({ "point": from }),
            PhysicalInputAction::LongPress {
                point: point(0.5, 0.8),
                duration: duration(InputDefaults::LONG_PRESS_MILLISECONDS),
            },
        ),
        (
            "drag",
            json!({ "from": from, "to": to }),
            PhysicalInputAction::Drag {
                from: point(0.5, 0.8),
                to: point(0.5, 0.4),
                hold_duration: duration(InputDefaults::DRAG_HOLD_MILLISECONDS),
                move_duration: duration(InputDefaults::DRAG_MOVE_MILLISECONDS),
            },
        ),
    ];
    for (name, arguments, action) in cases {
        let daemon = answering(receipt_wire());
        let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT_DEVICE)).await;
        server.call(name, with_device(arguments)).await.output();
        assert_eq!(daemon.invocations(), [dispatched(DEVICE, InputAction::Physical(action))], "{name}");
    }
}

#[tokio::test]
async fn every_receipt_conforms_to_the_closed_output_schema() {
    for (name, arguments, _) in variants() {
        // `Server::call` checks a successful answer against the tool's output schema.
        let mut server = Server::start(answering(full_receipt_wire()), Some(DEVICE)).await;
        server.call(name, arguments).await.output();
    }
}

#[tokio::test]
async fn both_formats_conform_to_the_closed_brief_schema() {
    let mut server = Server::start(answering(full_receipt_wire()), Some(DEVICE)).await;
    for format in ["compact", "full"] {
        server.call("go_home", json!({ "format": format })).await.output();
    }
}

#[tokio::test]
async fn a_brief_with_a_wait_carries_the_verdict_and_the_screen_as_lines() {
    let mut server = Server::start(answering(full_receipt_wire()), Some(DEVICE)).await;
    let result = server.call("go_home", json!({})).await;
    let object = result.output().as_object().unwrap();
    assert_eq!(object["outcome"], "performed");
    assert_eq!(object["changed"], true);
    assert_eq!(object["terminal"], "timedOut");
    // The field as read, never judged against the text sent: a mask formatted it.
    assert_eq!(object["field"], json!({ "value": "123.456.789-09" }));
    let screen = object["screen"].as_object().unwrap();
    assert!(!screen["lines"].as_array().unwrap().is_empty());
    assert!(!screen.contains_key("elements"));
    for dropped in [
        "actionId",
        "deviceId",
        "sessionId",
        "generation",
        "sequence",
        "timing",
        "metadata",
        "synchronization",
        "baseline",
    ] {
        assert!(!object.contains_key(dropped), "{dropped}");
    }
}

#[tokio::test]
async fn the_summary_carries_the_voiceover_notice_only_when_a_touch_bypasses_the_reader() {
    async fn text(reader: Option<Value>) -> String {
        let mut receipt = receipt_wire();
        if let Some(reader) = reader {
            receipt["screenReader"] = reader;
        }
        let mut server = Server::start(answering(receipt), Some(DEVICE)).await;
        server.call("go_home", json!({})).await.text()
    }
    let notice = "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the app \
                  directly. To drive VoiceOver use perform_screen_reader_action.";
    let bypassed = text(Some(json!({ "enabled": true, "reader": "voiceOver", "touchReachesReader": false }))).await;
    assert!(bypassed.contains(notice), "{bypassed}");
    for reader in [
        Some(json!({ "enabled": true, "reader": "voiceOver" })),
        Some(json!({ "enabled": false, "reader": "voiceOver", "touchReachesReader": false })),
        None,
    ] {
        assert!(!text(reader).await.contains("VoiceOver is on"));
    }
}

#[tokio::test]
async fn format_full_swaps_the_screen_lines_for_elements() {
    let mut server = Server::start(answering(full_receipt_wire()), Some(DEVICE)).await;
    let result = server.call("go_home", json!({ "format": "full" })).await;
    let screen = result.output()["screen"].as_object().unwrap();
    assert!(!screen.contains_key("lines"));
    assert!(!screen["elements"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn detail_is_not_an_accepted_argument() {
    let mut server = Server::start(answering(receipt_wire()), Some(DEVICE)).await;
    server.call("go_home", json!({ "detail": "full" })).await.refusal();
}

#[tokio::test]
async fn passes_action_identity_and_a_complete_synchronization_policy_unchanged() {
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT_DEVICE)).await;
    let completion = json!({
        "mode": "settled",
        "signal": "visual",
        "timeoutMilliseconds": 2_000,
        "pollIntervalMilliseconds": 50,
        "quietWindowMilliseconds": 250,
        "visualDifferenceThresholdPermille": 42,
    });
    let arguments = json!({ "deviceId": DEVICE, "actionId": ACTION, "completion": completion });
    server.call("go_home", arguments).await.output();
    assert_eq!(
        daemon.invocations(),
        [Invocation::PerformInput {
            device_id: DEVICE.into(),
            action: InputAction::Physical(PhysicalInputAction::Home),
            action_id: Some(ACTION.into()),
            completion: model(completion),
            scroll_into_view: false,
        }]
    );
}

#[tokio::test]
async fn uses_dispatch_when_completion_is_absent_and_the_daemon_selector_without_a_preflight() {
    for (environment, device) in [(Some(DEVICE), DEVICE), (None, "@started")] {
        let daemon = answering(receipt_wire());
        let mut server = Server::start(daemon.clone(), environment).await;
        server.call("go_home", json!({})).await.output();
        assert_eq!(daemon.invocations(), [dispatched(device, InputAction::Physical(PhysicalInputAction::Home))]);
    }
}

#[tokio::test]
async fn rejects_invalid_action_shapes_before_dispatch() {
    let middle = json!({ "x": 0.5, "y": 0.5 });
    let query = json!({ "accessibilityIdentifier": "continue" });
    let cases = [
        ("go_home", json!({ "query": query })),
        ("go_home", json!({ "text": "unexpected" })),
        ("tap", json!({ "point": { "x": 0.5, "y": 0.5, "z": 1 } })),
        ("tap", json!({ "point": { "x": 1.1, "y": 0.5 } })),
        ("long_press", json!({ "point": middle, "durationMilliseconds": 10_001 })),
        ("tap", json!({})),
        ("go_home", json!({ "completion": { "mode": "dispatch", "token": "secret" } })),
        ("tap", json!({ "target": query })),
        ("tap", json!({ "query": { "stableId": "stable-secret" } })),
        ("tap", json!({ "query": { "label": "", "accessibilityIdentifier": "continue" } })),
    ];
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    for (name, arguments) in cases {
        let result = server.call(name, with_device(arguments.clone())).await;
        assert!(result.is_error(), "{name} {arguments}");
        assert_eq!(result.error()["code"], "invalid_argument", "{name} {arguments}");
    }
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn clear_is_a_fill_with_no_text_and_a_fill_without_text_clears() {
    let city = json!({ "accessibilityIdentifier": "city" });
    let cases = [
        ("clear_text", json!({ "query": city })),
        ("fill", json!({ "query": city })),
        ("fill", json!({ "text": "", "query": city })),
    ];
    for (name, arguments) in cases {
        let daemon = answering(receipt_wire());
        let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT_DEVICE)).await;
        server.call(name, with_device(arguments)).await.output();
        assert_eq!(
            daemon.invocations(),
            [dispatched(DEVICE, element_fill(ApplicationTarget::Foreground, city.clone(), ""))],
            "{name}"
        );
    }
}

#[tokio::test]
async fn clear_refuses_a_text_so_a_value_never_hides_behind_it() {
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT_DEVICE)).await;
    let arguments = json!({ "text": "GRU", "query": { "accessibilityIdentifier": "city" } });
    server.call("clear_text", with_device(arguments)).await.refusal();
    assert_eq!(daemon.invocations(), []);
}

#[test]
fn verb_tools_have_closed_schemas_no_scope_or_kind_and_mutating_annotations() {
    let verbs = [
        "tap",
        "double_tap",
        "long_press",
        "swipe",
        "drag",
        "pinch",
        "type_text",
        "fill",
        "clear_text",
        "press_key",
        "press_button",
        "go_home",
        "go_back",
        "open_app_switcher",
        "shake",
    ];
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|tool| tool.name)
        .filter(|name| verbs.contains(&name.as_str()))
        .collect();
    assert_eq!(published, verbs);
    for name in verbs {
        let tool = tool(name);
        let properties = tool.input_schema["properties"].as_object().unwrap();
        assert_eq!(tool.input_schema["$schema"], trail_mcp::schema::DIALECT, "{name}");
        assert_eq!(tool.input_schema["additionalProperties"], false, "{name}");
        // The tool name already says the verb: nothing for the agent to discriminate.
        for hidden in ["action", "kind", "scope"] {
            assert!(!properties.contains_key(hidden), "{name} {hidden}");
        }
        let input = tool.input_schema.to_string();
        assert!(!input.contains("stableId") && !input.contains("target"), "{name}");
        // One closed shape: the brief (no detail).
        let output = tool.output_schema.unwrap();
        assert!(output.get("anyOf").is_none(), "{name}");
        assert_eq!(output["additionalProperties"], false, "{name}");
        let hints = tool.annotations;
        assert!(
            !hints.read_only_hint && !hints.destructive_hint && !hints.idempotent_hint && !hints.open_world_hint,
            "{name}"
        );
    }
    let properties = |name: &str| tool(name).input_schema["properties"].clone();
    // A point or an element where the verb had both; only an element for fill and clear.
    assert!(properties("tap").get("point").is_some() && properties("tap").get("query").is_some());
    assert!(properties("fill").get("point").is_none() && properties("fill").get("query").is_some());
    assert!(properties("clear_text").get("text").is_none());
    assert!(properties("swipe").get("query").is_none() && properties("swipe").get("scrollIntoView").is_none());
    assert!(properties("tap").get("scrollIntoView").is_some());
}

#[tokio::test]
async fn a_verb_takes_a_point_or_a_query_never_both_never_neither() {
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    let middle = json!({ "x": 0.5, "y": 0.5 });
    for arguments in [
        json!({}),
        json!({ "point": middle, "query": { "accessibilityIdentifier": "continue" } }),
        json!({ "point": middle, "kind": "tap" }),
    ] {
        server.call("tap", arguments).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn a_verb_rejects_a_client_supplied_action_instead_of_overwriting_it() {
    let daemon = answering(receipt_wire());
    let mut server = Server::start(daemon.clone(), Some(DEVICE)).await;
    let arguments = json!({ "point": { "x": 0.5, "y": 0.5 }, "action": { "kind": "home" } });
    server.call("tap", arguments).await.refusal();
    assert_eq!(daemon.invocations(), []);
}
