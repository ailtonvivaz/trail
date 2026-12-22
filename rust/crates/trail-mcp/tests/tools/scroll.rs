//! `scroll` takes the input tools' query and reaches the client's scroll; the input tools take
//! `scrollIntoView`.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client_models::*;

use crate::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};
use crate::fixtures;

const DEVICE: &str = "ios:simulator-1";
const APPLICATION: &str = "com.example.Sample";

fn scroll_result(device: &str, request: &ScrollRequest) -> ScrollResult {
    let until = request.until.as_ref().map_or(ElementWaitUntil::Actionable, |condition| condition.until);
    model(json!({
        "deviceId": device,
        "applicationId": request.application_id.as_deref().unwrap_or(APPLICATION),
        "scroll": { "swipes": 3, "direction": "down", "containerId": "node-4", "reachedEnd": false },
        "element": {
            "until": until,
            "satisfied": true,
            "state": "present",
            "matchedBy": "exact",
            "candidateCount": 1,
        },
        "screenReader": { "enabled": true, "reader": "voiceOver" },
        "metadata": metadata(),
    }))
}

fn daemon() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        scroll: Some(Box::new(|(device, request)| Ok(scroll_result(&device, &request)))),
        ..Handlers::default()
    })
}

fn requests(daemon: &FakeDaemon) -> Vec<ScrollRequest> {
    daemon
        .invocations()
        .into_iter()
        .map(|invocation| match invocation {
            Invocation::Scroll { request, .. } => request,
            other => panic!("not a scroll: {other:?}"),
        })
        .collect()
}

fn condition(value: Value) -> ElementWaitCondition {
    model(value)
}

#[tokio::test]
async fn until_within_direction_and_the_limits_reach_one_scroll() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({
        "deviceId": DEVICE,
        "applicationId": APPLICATION,
        "until": { "query": { "label": "Pagar", "role": "button" }, "until": "appears" },
        "direction": "down",
        "within": { "accessibilityIdentifier": "feed" },
        "maxSwipes": 6,
        "timeoutMs": 8_000,
    });
    let result = server.call("scroll", arguments).await;
    assert_eq!(
        result.output(),
        &json!({ "swipes": 3, "direction": "down", "reachedEnd": false, "element": { "state": "present" } })
    );
    let expected = ScrollRequest::new(ScrollOptions {
        application_id: Some(APPLICATION.into()),
        until: Some(condition(json!({ "query": { "label": "Pagar", "role": "button" }, "until": "appears" }))),
        direction: ScrollDirection::Down,
        within: Some(model(json!({ "accessibilityIdentifier": "feed" }))),
        max_swipes: 6,
        timeout_milliseconds: 8_000,
        expect_screen_reader: None,
    })
    .unwrap();
    assert_eq!(daemon.invocations(), [Invocation::Scroll { device_id: DEVICE.into(), request: expected }]);
}

#[tokio::test]
async fn a_brief_carries_the_screen_as_lines_and_format_full_its_elements() {
    let daemon = FakeDaemon::new(Handlers {
        scroll: Some(Box::new(|(device, request)| {
            let mut wire = serde_json::to_value(scroll_result(&device, &request)).unwrap();
            wire["terminalSnapshot"] = fixtures::full_snapshot_wire(&device, APPLICATION);
            Ok(model(wire))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    let compact = server.call("scroll", json!({ "deviceId": DEVICE })).await;
    let screen = &compact.output()["screen"];
    assert!(!screen["lines"].as_array().unwrap().is_empty());
    assert!(screen.get("elements").is_none());

    let full = server.call("scroll", json!({ "deviceId": DEVICE, "format": "full" })).await;
    let screen = &full.output()["screen"];
    assert!(screen.get("lines").is_none());
    assert!(!screen["elements"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn without_a_target_the_brief_has_no_element() {
    let daemon = FakeDaemon::new(Handlers {
        scroll: Some(Box::new(|(device, _)| {
            Ok(model(json!({
                "deviceId": device,
                "applicationId": APPLICATION,
                "scroll": { "swipes": 1, "direction": "down", "containerId": "node-4", "reachedEnd": true },
                "metadata": metadata(),
            })))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    let result = server.call("scroll", json!({ "deviceId": DEVICE })).await;
    assert_eq!(result.output(), &json!({ "swipes": 1, "direction": "down", "reachedEnd": true }));
}

#[tokio::test]
async fn detail_is_not_an_accepted_argument() {
    let mut server = Server::start(daemon(), None).await;
    server.call("scroll", json!({ "deviceId": DEVICE, "detail": "full" })).await.refusal();
}

#[tokio::test]
async fn no_arguments_scroll_one_page_with_the_defaults() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("scroll", json!({ "deviceId": DEVICE })).await.output();
    assert_eq!(requests(&daemon), [ScrollRequest::new(ScrollOptions::default()).unwrap()]);
}

#[tokio::test]
async fn a_target_text_means_has_text_and_a_target_alone_means_actionable() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    for until in [json!({ "query": { "value": "Total" } }), json!({ "query": { "value": "Total" }, "text": "R$ 10" })] {
        server.call("scroll", json!({ "deviceId": DEVICE, "until": until })).await.output();
    }
    let conditions: Vec<ElementWaitUntil> =
        requests(&daemon).into_iter().map(|request| request.until.unwrap().until).collect();
    assert_eq!(conditions, [ElementWaitUntil::Actionable, ElementWaitUntil::HasText]);
}

#[tokio::test]
async fn unknown_keys_a_disappears_condition_and_out_of_range_limits_are_refused() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    for arguments in [
        json!({ "swipes": 3 }),
        json!({ "until": { "query": { "value": "Go", "nope": true } } }),
        json!({ "within": { "value": "Feed", "nope": true } }),
        json!({ "until": { "query": { "value": "Go" }, "until": "disappears" } }),
        json!({ "maxSwipes": 0 }),
    ] {
        let mut arguments = arguments;
        arguments["deviceId"] = json!(DEVICE);
        server.call("scroll", arguments).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[test]
fn is_in_the_basic_toolset_and_offers_the_documented_arguments() {
    let command = trail_mcp::skill::CLI_COMMANDS.iter().find(|(name, _)| *name == "scroll");
    assert_eq!(command, Some(&("scroll", "trail scroll")));
    assert!(trail_mcp::TrailToolset::Basic.tool_names().iter().any(|name| *name == "scroll"));
    let properties = tool("scroll").input_schema["properties"].clone();
    let mut names: Vec<&str> = properties.as_object().unwrap().keys().map(String::as_str).collect();
    names.sort_unstable();
    assert_eq!(
        names,
        [
            "applicationId",
            "deviceId",
            "direction",
            "expectScreenReader",
            "format",
            "maxSwipes",
            "timeoutMs",
            "until",
            "within",
        ]
    );
    assert_eq!(properties["direction"]["enum"], json!(["auto", "up", "down", "left", "right"]));
    assert_eq!(properties["until"]["properties"]["until"]["enum"], json!(["appears", "actionable", "hasText"]));
}

#[tokio::test]
async fn the_input_tools_take_scroll_into_view_and_forward_it() {
    let receipt: ActionReceipt = model(json!({
        "actionId": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        "deviceId": DEVICE,
        "sessionId": "session-scroll",
        "generation": 1,
        "sequence": 1,
        "kind": "tap",
        "scope": "element",
        "outcome": "performed",
        "action": { "kind": "tap", "scope": "element" },
        "timing": {
            "queueNanoseconds": 1,
            "resolutionNanoseconds": 1,
            "dispatchNanoseconds": 1,
            "totalNanoseconds": 3,
        },
        "scroll": { "swipes": 2, "direction": "down", "containerId": "node-2", "reachedEnd": false },
        "metadata": metadata(),
    }));
    let daemon = FakeDaemon::new(Handlers {
        perform_input: Some(Box::new(move |_| Ok(receipt.clone()))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({
        "deviceId": DEVICE,
        "application": { "kind": "identifier", "identifier": APPLICATION },
        "query": { "value": "Pagar" },
    });
    let mut scrolling = arguments.clone();
    scrolling["scrollIntoView"] = json!(true);
    server.call("tap", scrolling).await.output();
    server.call("tap", arguments).await.output();
    let flags: Vec<bool> = daemon
        .invocations()
        .into_iter()
        .map(|invocation| match invocation {
            Invocation::PerformInput { scroll_into_view, .. } => scroll_into_view,
            other => panic!("not an input: {other:?}"),
        })
        .collect();
    assert_eq!(flags, [true, false]);
    assert_eq!(tool("tap").input_schema["properties"]["scrollIntoView"]["type"], "boolean");
}
