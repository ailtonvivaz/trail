//! The application tools.

use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};
use trail_client_models::*;

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};

const ENVIRONMENT: &str = "ios-simulator:environment";
const SELECTOR: &str = "7639d677";
const CANONICAL: &str = "ios-simulator:7639d677-0000-4000-8000-000000000001";
/// An install path is absolute on the computer that runs the test.
const BUNDLE: &str = if cfg!(windows) { "C:/tmp/Sample.app" } else { "/tmp/Sample.app" };
const APPLICATION: &str = "com.example.Sample";
const OTHER: &str = "com.example.Other";
const NAMES: [&str; 9] = [
    "list_apps",
    "get_app",
    "launch_app",
    "terminate_app",
    "install_app",
    "open_url",
    "select_app",
    "erase_app",
    "export_app",
];

fn app_metadata() -> Value {
    let mut wire = metadata();
    wire["correlationId"] = json!("app-correlation");
    wire
}

fn app_list() -> ApplicationList {
    model(json!({
        "applications": [
            { "applicationID": APPLICATION, "name": "Sample", "isSystem": false, "bundlePath": BUNDLE },
            { "applicationID": "com.apple.Preferences", "name": "Settings", "isSystem": true },
        ],
        "selectedApplicationID": APPLICATION,
        "metadata": app_metadata(),
    }))
}

fn app_context() -> ApplicationContextSnapshot {
    model(json!({
        "deviceId": CANONICAL,
        "sessionId": "session-app",
        "sessionGeneration": 2,
        "surface": "application",
        "surfaceApplicationId": OTHER,
        "visibleApplicationIds": [OTHER, APPLICATION],
        "selectedApplicationId": APPLICATION,
        "applicationPresence": {
            "targetApplicationId": APPLICATION,
            "targetApplicationInstanceId": "instance-1",
            "presence": "visible",
            "observedSurface": "application",
            "observedApplicationId": OTHER,
            "origin": "observed",
            "hint": {
                "applicationId": APPLICATION,
                "instanceId": "instance-1",
                "revision": { "generation": 2, "sequence": 5 },
                "observedAtMonotonicNanoseconds": 90,
            },
            "revision": { "generation": 2, "sequence": 6 },
            "observedAtMonotonicNanoseconds": 100,
            "relaunched": false,
        },
        "observationGeneration": 2,
        "observationSequence": 6,
        "observedAtMonotonicNanoseconds": 100,
        "health": "healthy",
        "lastFailureCode": "timeout",
        "metrics": { "eventCount": 4, "pullCount": 1, "recoveryCount": 0, "ignoredObservationCount": 2 },
        "metadata": app_metadata(),
    }))
}

fn receipt(operation: ApplicationOperation) -> ApplicationOperationReceipt {
    model(json!({
        "operation": operation,
        "deviceID": CANONICAL,
        "applicationID": APPLICATION,
        "selectedApplicationID": APPLICATION,
        "sessionID": "session-app",
        "generation": 2,
        "sequence": 7,
        "metadata": app_metadata(),
    }))
}

fn icon() -> ApplicationIconResult {
    ApplicationIconResult {
        descriptor: model(json!({
            "applicationID": APPLICATION,
            "availability": { "available": {} },
            "mediaType": "image/png",
            "byteCount": 4,
            "sha256": "a".repeat(64),
            "revision": "a".repeat(64),
        })),
        data: Some(vec![0x89, 0x50, 0x4E, 0x47]),
        metadata: model(app_metadata()),
    }
}

fn daemon() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        list_applications: Some(Box::new(|_| Ok(app_list()))),
        application_context: Some(Box::new(|_| Ok(app_context()))),
        application_operation: Some(Box::new(|operation| Ok(receipt(operation)))),
        application_icon: Some(Box::new(|_| Ok(icon()))),
        ..Handlers::default()
    })
}

fn wire<T: serde::Serialize>(value: &T) -> Value {
    serde_json::to_value(value).unwrap()
}

fn brief(operation: ApplicationOperation) -> Value {
    wire(&ApplicationBrief::from(&receipt(operation)))
}

/// The published tool of each application operation.
fn publishing(operation: &str) -> &'static str {
    match operation {
        "list" => "list_apps",
        "context" | "icon" | "info" => "get_app",
        "launch" | "activate" => "launch_app",
        "terminate" => "terminate_app",
        "install" => "install_app",
        "open_url" => "open_url",
        "select" => "select_app",
        "export" => "export_app",
        _ => "erase_app",
    }
}

#[tokio::test]
async fn each_application_operation_dispatches_once_and_matches_both_schemas() {
    use ApplicationOperation as Op;
    let device_id = || SELECTOR.to_owned();
    let application_id = || APPLICATION.to_owned();
    let named = || Some(APPLICATION.to_owned());
    let plain = ApplicationLaunchOptions::default();
    let relaunch = ApplicationLaunchOptions { relaunch: true, arguments: vec!["-UITests".into(), "1".into()] };
    let cases = [
        (
            "list",
            json!({}),
            wire(&ApplicationListBrief::from(&app_list())),
            Invocation::ListApplications { device_id: device_id() },
        ),
        (
            "context",
            json!({}),
            wire(&ApplicationFrontBrief::from(&app_context())),
            Invocation::ApplicationContext { device_id: device_id() },
        ),
        (
            "select",
            json!({ "applicationId": APPLICATION }),
            brief(Op::Select),
            Invocation::SelectApplication { device_id: device_id(), application_id: application_id() },
        ),
        (
            "install",
            json!({ "path": BUNDLE }),
            brief(Op::Install),
            Invocation::InstallApplication { device_id: device_id(), bundle: PathBuf::from(BUNDLE) },
        ),
        (
            "uninstall",
            json!({ "applicationId": APPLICATION }),
            wire(&receipt(Op::Uninstall)),
            Invocation::UninstallApplication { device_id: device_id(), application_id: application_id() },
        ),
        (
            "launch",
            json!({ "applicationId": APPLICATION }),
            brief(Op::Launch),
            Invocation::LaunchApplication { device_id: device_id(), application_id: named(), options: plain },
        ),
        (
            "launch",
            json!({ "applicationId": APPLICATION, "relaunch": true, "arguments": ["-UITests", "1"] }),
            brief(Op::Launch),
            Invocation::LaunchApplication { device_id: device_id(), application_id: named(), options: relaunch },
        ),
        (
            "activate",
            json!({ "applicationId": APPLICATION }),
            brief(Op::Activate),
            Invocation::ActivateApplication { device_id: device_id(), application_id: named() },
        ),
        (
            "terminate",
            json!({ "applicationId": APPLICATION }),
            brief(Op::Terminate),
            Invocation::TerminateApplication { device_id: device_id(), application_id: named() },
        ),
        (
            "reset",
            json!({ "applicationId": APPLICATION }),
            wire(&receipt(Op::Reset)),
            Invocation::ResetApplication { device_id: device_id(), application_id: named() },
        ),
        (
            "open_url",
            json!({ "url": "sample://checkout" }),
            brief(Op::OpenUrl),
            Invocation::OpenUrl { device_id: device_id(), url: "sample://checkout".into() },
        ),
        (
            "icon",
            json!({ "applicationId": APPLICATION }),
            wire(&ApplicationIconSummary::from(&icon().descriptor)),
            Invocation::ApplicationIconImage { device_id: device_id(), application_id: application_id() },
        ),
    ];
    for (operation, mut arguments, expected, invocation) in cases {
        let name = publishing(operation);
        arguments["operation"] = json!(operation);
        arguments["deviceId"] = json!(SELECTOR);
        let input = tool(name).input_schema;
        assert_eq!(crate::tools::schema::violations(&arguments, &input), Vec::<String>::new(), "{operation}");
        let daemon = daemon();
        let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT)).await;
        let result = server.call(name, arguments).await;
        assert_eq!(result.output(), &expected, "{operation}");
        assert_eq!(daemon.invocations(), [invocation], "{operation}");
    }
}

#[tokio::test]
async fn the_brief_receipt_is_operation_app_and_completed() {
    let mut server = Server::start(daemon(), Some(ENVIRONMENT)).await;
    let launch = server.call("launch_app", json!({ "operation": "launch", "applicationId": APPLICATION })).await;
    assert_eq!(launch.output(), &json!({ "operation": "launch", "app": APPLICATION, "completed": true }));

    let front = server.call("get_app", json!({ "operation": "context" })).await;
    // The split screen lists the focused application first.
    assert_eq!(
        front.output(),
        &json!({
            "deviceId": CANONICAL,
            "selectedApplicationId": APPLICATION,
            "app": OTHER,
            "surface": "application",
            "visible": [OTHER, APPLICATION],
        })
    );

    let list = server.call("list_apps", json!({})).await;
    let text = list.output().to_string();
    for forbidden in ["metadata", "bundlePath", BUNDLE, "correlation"] {
        assert!(!text.contains(forbidden), "{forbidden} in {text}");
    }

    server.call("launch_app", json!({ "operation": "launch", "detail": "full" })).await.refusal();
    let reset = json!({ "operation": "reset", "applicationId": APPLICATION, "detail": "full" });
    server.call("erase_app", reset).await.refusal();
}

#[tokio::test]
async fn erase_operations_answer_the_whole_receipt() {
    let mut server = Server::start(daemon(), Some(ENVIRONMENT)).await;
    for (operation, expected) in
        [("uninstall", ApplicationOperation::Uninstall), ("reset", ApplicationOperation::Reset)]
    {
        let arguments = json!({ "operation": operation, "applicationId": APPLICATION });
        let result = server.call("erase_app", arguments).await;
        assert_eq!(result.output(), &wire(&receipt(expected)), "{operation}");
    }
}

#[tokio::test]
async fn an_omitted_application_acts_on_the_selected_one() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT)).await;
    server.call("launch_app", json!({ "operation": "launch" })).await.output();
    server.call("terminate_app", json!({})).await.output();
    assert_eq!(
        daemon.invocations(),
        [
            Invocation::LaunchApplication {
                device_id: ENVIRONMENT.into(),
                application_id: None,
                options: ApplicationLaunchOptions::default(),
            },
            Invocation::TerminateApplication { device_id: ENVIRONMENT.into(), application_id: None },
        ]
    );
}

#[tokio::test]
async fn install_with_launch_installs_then_launches_and_answers_the_launch() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT)).await;
    let arguments = json!({ "deviceId": SELECTOR, "path": BUNDLE, "launch": true });
    let result = server.call("install_app", arguments).await;
    // The brief is the launch: it came back, so the install completed too.
    assert_eq!(result.output(), &brief(ApplicationOperation::Launch));
    assert_eq!(
        daemon.invocations(),
        [
            Invocation::InstallApplication { device_id: SELECTOR.into(), bundle: PathBuf::from(BUNDLE) },
            Invocation::LaunchApplication {
                device_id: SELECTOR.into(),
                application_id: Some(APPLICATION.into()),
                options: ApplicationLaunchOptions::default(),
            },
        ]
    );
}

#[tokio::test]
async fn launch_is_only_accepted_on_install() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT)).await;
    server.call("terminate_app", json!({ "deviceId": SELECTOR, "launch": true })).await.refusal();
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn invalid_application_shapes_are_refused_before_dispatch() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some(ENVIRONMENT)).await;
    for (name, arguments) in [
        ("get_app", json!({})),
        ("terminate_app", json!({ "operation": "kill" })),
        ("list_apps", json!({ "endpoint": "must-not-pass" })),
        ("get_app", json!({ "operation": "context", "applicationId": APPLICATION })),
        ("select_app", json!({})),
        ("erase_app", json!({ "operation": "uninstall" })),
        ("install_app", json!({})),
        ("install_app", json!({ "path": "build/Sample.app" })),
        ("open_url", json!({})),
        ("open_url", json!({ "url": "checkout" })),
        ("send_push", json!({"applicationId": APPLICATION, "payload": "@private.apns"})),
        ("send_push", json!({"applicationId": APPLICATION, "title":"Ready", "data":null})),
        ("send_push", json!({"applicationId": APPLICATION, "payload": null, "body":"mixed"})),
        ("send_push", json!({"applicationId": APPLICATION, "payload": {"aps":{"alert":"Ready"}}, "body":null})),
        ("send_push", json!({"applicationId": APPLICATION, "payload": {"aps":{"alert":"Ready"}}, "data": []})),
        ("send_push", json!({"applicationId": APPLICATION, "payload": {"aps":{"alert":"Ready"}}, "title":"mixed"})),
        ("send_push", json!({"applicationId": APPLICATION, "payload": {}, "endpoint":"not-accepted"})),
        ("launch_app", json!({ "operation": "launch", "arguments": "-UITests" })),
    ] {
        server.call(name, arguments.clone()).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[test]
fn application_tools_advertise_closed_schemas() {
    for name in NAMES {
        let tool = tool(name);
        assert_eq!(tool.input_schema["$schema"], trail_mcp::schema::DIALECT, "{name}");
        let branches =
            tool.input_schema["oneOf"].as_array().cloned().unwrap_or_else(|| vec![tool.input_schema.clone()]);
        assert!(branches.iter().all(|branch| branch["additionalProperties"] == false), "{name}");
        let output = tool.output_schema.unwrap();
        assert_eq!(output["$schema"], trail_mcp::schema::DIALECT, "{name}");
        let branches = output["anyOf"].as_array().cloned().unwrap_or_else(|| vec![output.clone()]);
        assert!(branches.iter().all(|branch| branch["additionalProperties"] == false), "{name}");
    }
}

fn details(extra: Value) -> ApplicationDetails {
    let mut wire = json!({
        "application": { "applicationID": APPLICATION, "name": "Sample", "isSystem": false },
        "buildType": "debug",
        "urlSchemes": [],
        "linkDomains": [],
        "metadata": app_metadata(),
    });
    for (key, value) in extra.as_object().unwrap() {
        wire[key] = value.clone();
    }
    model(wire)
}

#[test]
fn the_brief_info_drops_metadata_and_empty_lists_and_conforms() {
    let schema = tool("get_app").output_schema.unwrap();
    let details = details(json!({ "installedAt": "2023-11-14T22:13:20Z", "minimumOSVersion": "17.0" }));
    let brief = wire(&ApplicationInfoBrief::from(&details));
    assert!(brief.get("metadata").is_none() && brief.get("urlSchemes").is_none());
    assert!(brief["installedAt"].is_string());
    assert_eq!(crate::tools::schema::violations(&brief, &schema), Vec::<String>::new());
}

#[test]
fn info_with_data_access_and_distribution_conforms() {
    let schema = tool("get_app").output_schema.unwrap();
    let details = details(
        json!({ "dataAccess": "documents", "distribution": "adHoc", "pushUnavailableReason":"push_requires_simulator" }),
    );
    let output = wire(&ApplicationInfoBrief::from(&details));
    assert_eq!(output["dataAccess"], "documents");
    assert_eq!(output["distribution"], "adHoc");
    assert_eq!(output["pushUnavailableReason"], "push_requires_simulator");
    assert_eq!(crate::tools::schema::violations(&output, &schema), Vec::<String>::new());
}

#[test]
fn only_the_default_device_binds_to_the_clients_session() {
    let select =
        |explicit, client| trail_client::session_device_selector(explicit, None, Some(client), "deviceId").unwrap();
    assert_eq!(select(None, "first"), "@session:first:@started");
    assert_ne!(select(None, "second"), select(None, "first"));
    assert_eq!(select(Some("B"), "first"), "B");
    assert_eq!(select(None, "first"), "@session:first:@started");
}

#[test]
fn simulated_push_requires_a_named_app_and_keeps_notification_data_as_strings() {
    let input = tool("send_push").input_schema;
    let valid = json!({"applicationId":"com.example.app","title":"Order ready","data":[{"key":"order","value":"42"}]});
    assert_eq!(crate::tools::schema::violations(&valid, &input), Vec::<String>::new());
    assert_eq!(input["additionalProperties"], false);
    for payload in [
        json!({"aps":{"alert":"Ready","mutable-content":1},"order":{"items":[42,true]}}),
        json!({"notification":{"title":"Ready"},"data":{"order":"42"}}),
    ] {
        let full = json!({"applicationId": APPLICATION, "payload":payload});
        assert!(crate::tools::schema::violations(&full, &input).is_empty());
    }
    for bad in [
        json!({"applicationId":"com.example.app","payload":"@file.apns"}),
        json!({"applicationId":"com.example.app","data":[{"key":"order","value":42}]}),
        json!({"body":"Order"}),
        json!({"applicationId":"com.example.app","component":"Other"}),
    ] {
        assert!(!crate::tools::schema::violations(&bad, &input).is_empty());
    }
}
