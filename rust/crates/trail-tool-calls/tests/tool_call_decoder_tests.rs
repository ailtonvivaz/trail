use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};
use trail_api as api;
use trail_tool_calls::{
    ToolCall, ToolCallApplication, ToolCallDecoder, ToolCallError, ToolCallInput, ToolCallObject, ToolCallStep,
    ToolCallValue, ToolCallVariables,
};

fn object(step: &str) -> ToolCallObject {
    serde_json::from_str(step).unwrap()
}

fn values(values: &[(&str, &str)]) -> BTreeMap<String, String> {
    values.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect()
}

/// A step read from JSON, as a batch carries it.
fn step(text: &str) -> ToolCallStep {
    ToolCallDecoder::decode(&object(text), 0, &BTreeMap::new(), None).unwrap()
}

fn refusal(text: &str) -> ToolCallError {
    ToolCallDecoder::decode(&object(text), 2, &BTreeMap::new(), None).expect_err(text)
}

fn input(step: ToolCallStep) -> ToolCallInput {
    let ToolCall::Input(input) = step.call else { panic!("not an input: {step:?}") };
    input
}

/// The action as the JSON the single call sends.
fn action(text: &str) -> Value {
    serde_json::to_value(input(step(text)).action).unwrap()
}

fn foreground() -> Value {
    json!({ "kind": "foreground" })
}

#[test]
fn a_query_in_text_that_starts_with_the_sigil_names_a_snapshot_element() {
    let decoded = step(r#"{"fill": {"query": "@e3", "text": "Ada"}}"#);
    assert_eq!((decoded.tool.as_str(), decoded.summary.as_str()), ("fill", "fill @e3"));
    let input = input(decoded);
    assert_eq!(
        serde_json::to_value(&input.action).unwrap(),
        json!({
            "scope": "element", "kind": "fill", "application": foreground(),
            "query": { "elementId": "@e3" }, "text": "Ada",
        })
    );
    assert_eq!(input.completion, None);
    assert!(input.targets_element);
}

#[test]
fn other_query_text_is_the_elements_value_as_the_cli_argument_reads_it() {
    let expected = json!({
        "scope": "element", "kind": "tap", "application": foreground(), "query": { "value": "Save" },
    });
    assert_eq!(action(r#"{"tap": {"query": "Save"}}"#), expected);
}

#[test]
fn a_point_taps_the_screen() {
    let decoded = step(r#"{"tap": {"point": {"x": 0.5, "y": 0.25}}}"#);
    assert_eq!(decoded.summary, "tap 0.5,0.25");
    assert_eq!(
        serde_json::to_value(input(decoded).action).unwrap(),
        json!({ "scope": "physical", "kind": "tap", "point": { "x": 0.5, "y": 0.25 } })
    );
}

#[test]
fn left_out_durations_take_the_single_calls_defaults() {
    assert_eq!(
        action(r#"{"long_press": {"query": {"label": "Row"}}}"#),
        json!({
            "scope": "element", "kind": "longPress", "application": foreground(),
            "query": { "label": "Row" }, "durationMilliseconds": 650,
        })
    );
    assert_eq!(action(r#"{"go_back": {}}"#), json!({ "scope": "physical", "kind": "back", "bestEffort": false }));
    let swipe = r#"{"swipe": {"from": {"x": 0.5, "y": 0.8}, "to": {"x": 0.5, "y": 0.2}, "fingers": 1.0}}"#;
    assert_eq!(step(swipe).summary, "swipe 0.5,0.8 → 0.5,0.2");
    assert_eq!(
        action(swipe),
        json!({
            "scope": "physical", "kind": "swipe", "durationMilliseconds": 300,
            "from": { "x": 0.5, "y": 0.8 }, "to": { "x": 0.5, "y": 0.2 },
        })
    );
}

#[test]
fn clear_text_is_a_fill_with_no_text() {
    let expected = json!({
        "scope": "element", "kind": "fill", "application": foreground(),
        "query": { "elementId": "@e9" }, "text": "",
    });
    assert_eq!(action(r#"{"clear_text": {"query": "@e9"}}"#), expected);
}

#[test]
fn a_completion_keeps_what_the_step_said_and_fills_the_rest() {
    let policy = |step_text: &str| serde_json::to_value(input(step(step_text)).completion).unwrap();
    assert_eq!(
        policy(r#"{"tap": {"query": "Go", "completion": {"mode": "change", "timeoutMilliseconds": 2000}}}"#),
        json!({
            "mode": "change", "signal": "semantic", "timeoutMilliseconds": 2000,
            "pollIntervalMilliseconds": 100, "quietWindowMilliseconds": 300,
            "visualDifferenceThresholdPermille": 20,
        })
    );
    // Left-out knobs never exceed a short timeout the step gave.
    let short = policy(r#"{"tap": {"query": "Go", "completion": {"mode": "change", "timeoutMilliseconds": 50}}}"#);
    assert_eq!((&short["pollIntervalMilliseconds"], &short["quietWindowMilliseconds"]), (&json!(50), &json!(50)));
}

#[test]
fn step_keys_sit_beside_the_tool() {
    let decoded = step(r#"{"tap": {"query": "Go"}, "title": "Go on", "timeout": "1.5s"}"#);
    assert_eq!((decoded.title.as_deref(), decoded.timeout_milliseconds), (Some("Go on"), Some(1_500)));
    // An element is named inside the query; a step has no id of its own.
    let refused = refusal(r#"{"tap": {"query": "Go"}, "id": "go"}"#);
    assert_eq!((refused.tool, refused.field.as_deref()), (None, Some("id")));
}

#[test]
fn a_tool_with_no_arguments_may_be_written_with_null() {
    assert_eq!(step(r#"{"go_home": null}"#).summary, "go_home");
}

#[test]
fn a_name_takes_its_value_and_the_step_remembers_the_name_not_the_value() {
    let fill = object(r#"{"fill": {"query": "@e4", "text": "${PASSWORD}"}}"#);
    let decoded = ToolCallDecoder::decode(&fill, 0, &values(&[("PASSWORD", "s3cret")]), None).unwrap();
    assert_eq!(decoded.variables, BTreeSet::from(["PASSWORD".to_owned()]));
    assert!(!decoded.summary.contains("s3cret"));
    let api::InputAction::ElementFillAction(fill) = input(decoded).action else { panic!("not a fill") };
    assert_eq!(fill.text, "s3cret");
}

#[test]
fn a_dollar_that_names_nothing_stays_as_written() {
    let text = r#"{"fill": {"query": "@e4", "text": "$5 ${lower} ${A${B}"}}"#;
    let decoded = ToolCallDecoder::decode(&object(text), 0, &values(&[("B", "b")]), None).unwrap();
    let api::InputAction::ElementFillAction(fill) = input(decoded).action else { panic!("not a fill") };
    assert_eq!(fill.text, "$5 ${lower} ${Ab");
}

#[test]
fn a_name_without_a_value_is_refused() {
    let refused = refusal(r#"{"fill": {"query": "@e4", "text": "${PASSWORD}"}}"#);
    let expected = ToolCallError {
        step: 2,
        tool: Some("fill".to_owned()),
        field: None,
        message: "No value for ${PASSWORD}.".to_owned(),
    };
    assert_eq!(refused, expected);
}

#[test]
fn wait_for_element_is_an_element_wait_with_the_single_calls_policy() {
    let decoded = step(r#"{"wait_for_element": {"query": "Done", "until": "appears", "timeoutMilliseconds": 3000}}"#);
    assert_eq!(decoded.summary, "wait_for_element \"Done\" appears");
    let ToolCall::Wait(wait) = decoded.call else { panic!("not a wait") };
    assert_eq!(
        serde_json::to_value(wait.policy).unwrap(),
        json!({
            "mode": "element", "signal": "semantic", "timeoutMilliseconds": 3000,
            "pollIntervalMilliseconds": 100, "quietWindowMilliseconds": 300,
            "visualDifferenceThresholdPermille": 20,
        })
    );
    let element = serde_json::to_value(wait.element).unwrap();
    assert_eq!(element, json!({ "query": { "value": "Done" }, "until": "appears" }));
}

#[test]
fn a_wait_without_its_own_timeout_takes_the_steps() {
    let decoded = step(r#"{"wait_for_settled": {"applicationId": "com.example.app"}, "timeout": 200}"#);
    let ToolCall::Wait(wait) = decoded.call else { panic!("not a wait") };
    assert_eq!((wait.application_id.as_deref(), wait.element), (Some("com.example.app"), None));
    assert_eq!(
        serde_json::to_value(wait.policy).unwrap(),
        json!({
            "mode": "settled", "signal": "semantic", "applicationId": "com.example.app", "timeoutMilliseconds": 200,
            "pollIntervalMilliseconds": 100, "quietWindowMilliseconds": 200,
            "visualDifferenceThresholdPermille": 20,
        })
    );
}

#[test]
fn assert_element_reads_the_element_waits_arguments() {
    let decoded = step(r#"{"assert_element": {"query": {"label": "Total"}, "until": "hasText", "text": "$5"}}"#);
    let ToolCall::AssertElement(assertion) = decoded.call else { panic!("not an assertion") };
    let element = serde_json::to_value(assertion.element).unwrap();
    assert_eq!(element, json!({ "query": { "label": "Total" }, "until": "hasText", "text": "$5" }));
    assert_eq!(assertion.timeout_milliseconds, None);
}

#[test]
fn a_scroll_target_without_until_is_actionable() {
    let decoded = step(r#"{"scroll": {"until": {"query": "Footer"}, "direction": "down"}}"#);
    assert_eq!(decoded.summary, "scroll down to \"Footer\"");
    let ToolCall::Scroll(scroll) = decoded.call else { panic!("not a scroll") };
    let until = serde_json::to_value(scroll.until).unwrap();
    assert_eq!(until, json!({ "query": { "value": "Footer" }, "until": "actionable" }));
    assert_eq!(scroll.direction, Some(api::ScrollDirection::Down));
}

#[test]
fn application_tools_carry_their_operation() {
    let application = |text: &str| {
        let ToolCall::Application(application) = step(text).call else { panic!("not an application step") };
        application
    };
    assert_eq!(
        application(r#"{"launch_app": {"applicationId": "com.example.app", "relaunch": true}}"#),
        ToolCallApplication {
            operation: api::ApplicationOperation::Launch,
            application_id: Some("com.example.app".to_owned()),
            url: None,
            relaunch: Some(true),
            arguments: None,
        }
    );
    let erase = application(r#"{"erase_app": {"operation": "clear_data"}}"#);
    assert_eq!(erase.operation, api::ApplicationOperation::ClearData);
    assert_eq!(
        application(r#"{"open_url": {"url": "example://home"}}"#),
        ToolCallApplication {
            operation: api::ApplicationOperation::OpenUrl,
            application_id: None,
            url: Some("example://home".to_owned()),
            relaunch: None,
            arguments: None,
        }
    );
}

#[test]
fn refusals_name_the_step_the_tool_and_the_argument() {
    let cases: &[(&str, Option<&str>, Option<&str>, &str)] = &[
        (r#"{"tap": {"query": "a"}, "fill": {}}"#, None, None, "A step has one tool key; found fill, tap."),
        (r#"{"title": "Only"}"#, None, None, r#"A step needs one tool key, like {"tap": {...}}."#),
        (
            r#"{"tap": {"query": "a", "deviceId": "x"}}"#,
            Some("deviceId"),
            Some("tap"),
            "Unknown argument deviceId. The batch sets it once for every step.",
        ),
        (
            r#"{"go_home": {"text": "x"}}"#,
            Some("text"),
            Some("go_home"),
            "Unknown argument text. go_home takes: completion, expectScreenReader.",
        ),
        (
            r#"{"tap": {"query": "a", "point": {"x": 0, "y": 0}}}"#,
            None,
            Some("tap"),
            "tap takes either point or query.",
        ),
        (r#"{"fill": {"text": "a"}}"#, Some("query"), Some("fill"), "Missing argument query."),
        (
            r#"{"tap": {"query": {"name": "a"}}}"#,
            Some("query.name"),
            Some("tap"),
            "Unknown query key name. Keys: accessibilityIdentifier, elementId, index, label, role, value.",
        ),
        (
            r#"{"press_key": {}}"#,
            None,
            Some("press_key"),
            "A value is not one press_key accepts: check each argument against the press_key tool.",
        ),
        (r#"{"type_text": []}"#, None, Some("type_text"), "The arguments of type_text are an object; found a list."),
        (
            r#"{"type_text": {"text": "a", "application": {"kind": "foreground"}}}"#,
            Some("application"),
            Some("type_text"),
            "application goes with query.",
        ),
        (
            r#"{"erase_app": {}}"#,
            Some("operation"),
            Some("erase_app"),
            "Missing argument operation: uninstall, reset, clear_data.",
        ),
        (r#"{"open_url": {"url": "not a url"}}"#, Some("url"), Some("open_url"), "url is an absolute URL."),
        (
            r#"{"tap": {"query": "a"}, "timeout": "2m"}"#,
            Some("timeout"),
            Some("tap"),
            "timeout is a duration from 1ms to 60s, like 500ms or 5s.",
        ),
        (r#"{"tap": {"query": "a"}, "title": ""}"#, Some("title"), Some("tap"), "title is non-empty text; found text."),
        (
            r#"{"launch_app": {"arguments": ["a", 1]}}"#,
            Some("arguments"),
            Some("launch_app"),
            "arguments is a list of text.",
        ),
        (
            r#"{"scroll": {"until": {"query": "a", "timeoutMs": 5}}}"#,
            Some("until.timeoutMs"),
            Some("scroll"),
            "Unknown argument until.timeoutMs.",
        ),
    ];
    for (text, field, tool, message) in cases {
        let refused = refusal(text);
        assert_eq!(
            (refused.step, refused.field.as_deref(), refused.tool.as_deref(), refused.message.as_str()),
            (2, *field, *tool, *message),
            "{text}"
        );
    }
}

/// The place of a value the wire type refuses, as the reference decoder names it.
#[test]
fn a_value_the_single_call_refuses_is_named_by_its_place() {
    let unfit = "A value is not one tap accepts: check each argument against the tap tool.";
    let tap = |completion: &str| refusal(&format!(r#"{{"tap": {{"query": "a", "completion": {completion}}}}}"#));
    for (completion, message) in [
        (r#"{"timeoutMilliseconds": 5}"#, "Missing argument mode."),
        (r#"{"mode": "never"}"#, "Bad value at mode."),
        (r#"{"mode": "change", "timeoutMilliseconds": "5"}"#, "Bad value at timeoutMilliseconds."),
        (r#"{"mode": "change", "timeoutMilliseconds": 5.5}"#, unfit),
        (r#"{"mode": "change", "extra": 1}"#, unfit),
        ("null", unfit),
        ("\"change\"", unfit),
    ] {
        let refused = tap(completion);
        assert_eq!((refused.field.as_deref(), refused.message.as_str()), (Some("completion"), message), "{completion}");
    }
    let wait = refusal(r#"{"wait_for_element": {"query": {"role": "nothing"}, "until": "appears"}}"#);
    assert_eq!((wait.field, wait.message.as_str()), (None, "Bad value at query.role."));
}

#[test]
fn a_tool_outside_the_plans_vocabulary_lists_the_ones_it_has() {
    let refused = refusal(r#"{"snapshot": {}}"#);
    assert_eq!((refused.field.as_deref(), refused.tool.as_deref()), (None, Some("snapshot")));
    let said = refused.to_string();
    assert!(said.starts_with("Step 3 (snapshot): snapshot cannot run in a batch. Tools: tap, double_tap,"), "{said}");
    assert_eq!(ToolCallDecoder::argument_keys("snapshot"), None);
    assert_eq!(ToolCallDecoder::argument_keys("open_url"), Some(BTreeSet::from(["url"])));
    assert_eq!(ToolCallDecoder::tool_names().count(), 21);
}

#[test]
fn a_batch_refuses_a_name_outside_text_and_query() {
    let values = values(&[("PASSWORD", "hunter2")]);
    let decode = |text: &str| {
        let allowed = Some(&ToolCallDecoder::BATCH_VARIABLE_ARGUMENTS[..]);
        ToolCallDecoder::decode(&object(text), 0, &values, allowed)
    };
    for (text, field) in [
        (r#"{"open_url": {"url": "https://example.com/?p=${PASSWORD}"}}"#, "url"),
        (r#"{"launch_app": {"applicationId": "com.example.app", "arguments": ["${PASSWORD}"]}}"#, "arguments"),
    ] {
        let refused = decode(text).unwrap_err();
        assert_eq!(refused.field.as_deref(), Some(field));
        assert_eq!(refused.message, format!("${{PASSWORD}} goes only in query or text, never in {field}."));
    }
    let typed = decode(r#"{"type_text": {"text": "${PASSWORD}"}}"#).unwrap();
    assert_eq!(typed.variables, BTreeSet::from(["PASSWORD".to_owned()]));
}

#[test]
fn the_names_of_a_step_come_in_order_once_each() {
    let step = object(r#"{"fill": {"text": "${B} ${A} ${b} ${A${C}", "query": "${A}"}, "title": "${D_1}"}"#);
    assert_eq!(ToolCallVariables::names_in_step(&step), ["A", "B", "D_1"]);
}

#[test]
fn only_the_sigil_and_ascii_digits_name_an_element() {
    for (text, is_reference) in
        [("@e3", true), ("@e23", true), ("@e", false), ("@elena", false), ("@e²", false), ("@e٣", false), ("e3", false)]
    {
        assert_eq!(ToolCallVariables::is_element_reference(text), is_reference, "{text}");
    }
}

#[test]
fn a_whole_number_is_an_integer_however_it_is_written() {
    let read: Vec<ToolCallValue> =
        serde_json::from_str("[5, 5.0, 1e3, 1.5, -0.0, 9223372036854775808, null, true]").unwrap();
    assert_eq!(
        read,
        [
            ToolCallValue::Integer(5),
            ToolCallValue::Integer(5),
            ToolCallValue::Integer(1_000),
            ToolCallValue::Number(1.5),
            ToolCallValue::Integer(0),
            ToolCallValue::Unsigned(9_223_372_036_854_775_808),
            ToolCallValue::Null,
            ToolCallValue::Bool(true),
        ]
    );
}

#[test]
fn push_steps_name_the_app_without_recording_the_payload_in_the_summary() {
    use trail_application::{NotificationOperation, PushMessage};
    let push = step(r#"{"send_push":{"applicationId":"com.example.app","body":"Order ready","data":{"order":"42"}}}"#);
    assert_eq!(push.summary, "send_push com.example.app");
    assert_eq!(
        push.call,
        ToolCall::Notification(NotificationOperation::SendPush(
            PushMessage::new(
                "com.example.app".into(),
                None,
                Some("Order ready".into()),
                Some([("order".into(), "42".into())].into()),
                None,
            )
            .unwrap()
        ))
    );
    assert_eq!(
        step(r#"{"open_notifications":{}}"#).call,
        ToolCall::Notification(NotificationOperation::OpenNotifications)
    );
}

#[test]
fn a_push_step_keeps_a_complete_document_private_and_rejects_mixed_inputs() {
    use trail_application::{NotificationOperation, PushContent};
    let raw = json!({"aps":{"alert":"Ready"}, "order":{"id":9_223_372_036_854_775_809_u64, "paid":true, "items":["one",null]}});
    let decoded = step(&json!({"send_push":{"applicationId":"com.example.app", "payload":raw}}).to_string());
    assert_eq!(decoded.summary, "send_push com.example.app");
    let ToolCall::Notification(NotificationOperation::SendPush(message)) = decoded.call else {
        panic!("expected a push")
    };
    let PushContent::Payload(document) = message.content else { panic!("expected a complete document") };
    assert_eq!(json!(document), raw);
    for invalid in [
        r#"{"send_push":{"applicationId":"com.example.app","payload":[]}}"#,
        r#"{"send_push":{"applicationId":"com.example.app","payload":{"aps":{"alert":"private"}},"body":null}}"#,
        r#"{"send_push":{"applicationId":"com.example.app","payload":null,"title":"private"}}"#,
        r#"{"send_push":{"applicationId":"com.example.app","payload":{"aps":{"alert":"private"}},"title":"mixed"}}"#,
    ] {
        let error = refusal(invalid);
        assert_eq!(error.field.as_deref(), Some("payload"));
        assert!(!error.message.contains("private"));
    }
}
