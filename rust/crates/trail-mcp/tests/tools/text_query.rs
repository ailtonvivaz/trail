//! A query written as text, as the CLI's argument and a batch step take it: `@e3` names an element of
//! the last screen read, any other text is the element's value.

use serde_json::{Value, json};
use trail_client_models::*;
use trail_mcp::support::text_queries;

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, tool};

fn rewritten(arguments: Value) -> Value {
    let Value::Object(arguments) = arguments else { panic!("arguments are an object") };
    Value::Object(text_queries(arguments))
}

#[test]
fn text_becomes_the_query_object_at_query_within_and_until_query_and_an_object_stays_as_sent() {
    let arguments = json!({
        "query": "@e3",
        "within": "Results",
        "until": { "query": "@elena", "until": "appears" },
        "text": "@e9",
    });
    assert_eq!(
        rewritten(arguments),
        json!({
            "query": { "elementId": "e3" },
            "within": { "value": "Results" },
            "until": { "query": { "value": "@elena" }, "until": "appears" },
            "text": "@e9",
        })
    );
    let object = json!({ "query": { "label": "Save", "role": "button" } });
    assert_eq!(rewritten(object.clone()), object);
}

#[test]
fn every_tool_that_takes_a_query_publishes_text_or_the_query_object() {
    let names = [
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
        "wait_for_screen_change",
        "wait_for_settled",
        "wait_for_element",
        "scroll",
    ];
    let mut checked = Vec::new();
    for name in names {
        let schema = tool(name).input_schema;
        for key in ["query", "within"] {
            let Some(property) = schema["properties"].get(key) else { continue };
            let first = property["anyOf"].get(0).unwrap_or_else(|| panic!("{name}.{key}"));
            assert_eq!(first["type"], "string", "{name}.{key}");
            checked.push(format!("{name}.{key}"));
        }
    }
    for expected in ["tap.query", "wait_for_element.query", "scroll.within"] {
        assert!(checked.iter().any(|one| one == expected), "{expected}");
    }
}

#[tokio::test]
async fn tap_with_a_text_query_sends_the_elements_value() {
    let daemon = FakeDaemon::new(Handlers::default());
    let mut server = Server::start(daemon.clone(), None).await;
    // The fake has no answer for input; the request it recorded is what counts.
    server.call("tap", json!({ "deviceId": "ios:simulator-1", "query": "Save" })).await;
    let invocations = daemon.invocations();
    let Some(Invocation::PerformInput { action, .. }) = invocations.first() else {
        panic!("expected one element tap, got {invocations:?}");
    };
    let InputAction::Element(ElementInputAction::Tap { query, .. }) = action else {
        panic!("expected one element tap, got {action:?}");
    };
    let expected: ElementQuery = serde_json::from_value(json!({ "value": "Save" })).unwrap();
    assert_eq!(query, &expected);
}
