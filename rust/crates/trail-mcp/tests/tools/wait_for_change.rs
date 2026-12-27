//! `wait_for_state_change`: one reading of an observation topic.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode};

use crate::tools::daemon::{Element, FakeDaemon, Handlers, Invocation, Observation, Server, metadata, tool};

const TOOL: &str = "wait_for_state_change";

fn observing(script: impl Fn(&str) -> Observation + Send + Sync + 'static) -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers { observe: Some(Box::new(script)), ..Handlers::default() })
}

fn value(value: Value, revision: u64) -> Element {
    Element::Value(value, revision)
}

fn unavailable(code: TrailClientErrorCode, revision: u64) -> Element {
    Element::Unavailable(TrailClientError::new(code, "off"), revision)
}

fn labels(daemon: &FakeDaemon) -> Vec<String> {
    daemon
        .invocations()
        .into_iter()
        .map(|invocation| match invocation {
            Invocation::Observe(label) => label,
            other => panic!("not an observation: {other:?}"),
        })
        .collect()
}

async fn wait(server: &mut Server, arguments: Value) -> Value {
    server.call(TOOL, arguments).await.output().clone()
}

fn devices(identifiers: &[&str]) -> Value {
    let devices: Vec<Value> = identifiers
        .iter()
        .map(|id| {
            json!({
                "deviceId": id,
                "reference": id,
                "platform": "ios",
                "environment": "simulator",
                "name": id,
                "runtime": "iOS 27.2",
                "observedState": "started",
                "bootIdentity": format!("boot-{id}"),
                "sessionReadiness": "ready",
                "known": false,
                "observedMonotonicNanoseconds": 1,
            })
        })
        .collect();
    json!({
        "devices": devices,
        "diagnostics": [],
        "notConfigured": [],
        "configurationRequired": false,
        "metadata": metadata(),
    })
}

fn sessions() -> Value {
    json!({ "snapshots": [{
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "daemonBootId": "daemon-test",
        "generation": 1,
        "bootIdentity": "boot-ios:one",
        "state": "ready",
        "readiness": "ready",
        "owners": [],
        "claims": [],
        "refcount": 0,
        "health": "healthy",
        "createdMonotonicNanoseconds": 100,
        "idleSinceMonotonicNanoseconds": 101,
        "staleReleaseCount": 0,
    }] })
}

#[test]
fn the_schema_is_closed_bounded_like_the_synchronization_wait_and_read_only() {
    let tool = tool(TOOL);
    let input = &tool.input_schema;
    assert_eq!(input["additionalProperties"], false);
    assert_eq!(
        input["properties"]["topic"]["enum"],
        json!([
            "devices",
            "sessions",
            "applicationContext",
            "permissions",
            "camera",
            "microphone",
            "soundOutput",
            "locationTrip",
            "locationTripPath",
            "deviceDrivers",
            "screenReader",
            "screenReaderCursor",
            "networkCondition",
            "hostCameras",
            "screenGeometry",
            "location",
            "locationPlaces",
            "deepLinks",
            "microphonePresets",
            "appDataSources",
            "appDataContent",
            "appDataTable",
            "perception",
            "accessibilityTree",
            "screenGate",
            "fold",
            "performance",
            "simulatorServices",
            "accessibilitySettings",
            "reactNative",
            "networkTraffic",
            "biometricEnrollment",
            "captures",
            "commandLink",
            "applications",
            "regional",
            "rotationLock",
            "crashes",
        ])
    );
    assert_eq!(input["required"], json!(["topic"]));
    assert_eq!(
        input["properties"]["timeoutMs"]["maximum"],
        json!(trail_client_models::SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS)
    );
    assert!(tool.annotations.read_only_hint);
    assert!(!tool.annotations.destructive_hint && !tool.annotations.open_world_hint);
    assert_eq!(tool.output_schema.unwrap()["additionalProperties"], false);
}

#[tokio::test]
async fn without_since_revision_the_current_value_comes_back_at_once() {
    let daemon = observing(|_| Observation::of([value(devices(&["ios:one"]), 7)]));
    let mut server = Server::start(daemon, None).await;
    let output = wait(&mut server, json!({ "topic": "devices" })).await;
    assert_eq!(output["changed"], false);
    assert_eq!(output["revision"], 7);
    assert_eq!(output["value"]["devices"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn with_since_revision_it_waits_past_stale_and_old_revisions() {
    let daemon = observing(|_| {
        Observation::of([
            value(devices(&["ios:one"]), 3),
            Element::Stale,
            Element::Current,
            value(devices(&["ios:one", "ios:two"]), 4),
        ])
    });
    let mut server = Server::start(daemon, None).await;
    let output = wait(&mut server, json!({ "topic": "devices", "sinceRevision": 3, "timeoutMs": 5_000 })).await;
    assert_eq!(output["changed"], true);
    assert_eq!(output["revision"], 4);
    assert_eq!(output["value"]["devices"].as_array().unwrap().len(), 2);
}

#[tokio::test]
async fn a_lower_revision_after_a_daemon_restart_counts_as_a_change() {
    let daemon = observing(|_| {
        Observation::of([value(devices(&["ios:one"]), 40), Element::Stale, value(devices(&["ios:one", "ios:two"]), 1)])
    });
    let mut server = Server::start(daemon, None).await;
    let output = wait(&mut server, json!({ "topic": "devices", "sinceRevision": 40, "timeoutMs": 5_000 })).await;
    assert_eq!(output["changed"], true);
    assert_eq!(output["revision"], 1);
}

#[tokio::test]
async fn a_timeout_answers_unchanged_with_the_current_revision_and_no_value() {
    let daemon = observing(|_| Observation { elements: vec![value(sessions(), 5)], keep_open: true });
    let mut server = Server::start(daemon, None).await;
    let output = wait(&mut server, json!({ "topic": "sessions", "sinceRevision": 5, "timeoutMs": 50 })).await;
    assert_eq!(output, json!({ "changed": false, "revision": 5 }));
}

#[tokio::test]
async fn sessions_are_wrapped_like_the_session_list() {
    let daemon = observing(|_| Observation::of([value(sessions(), 1)]));
    let mut server = Server::start(daemon, None).await;
    let output = wait(&mut server, json!({ "topic": "sessions" })).await;
    assert_eq!(output["value"]["sessions"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn application_context_observes_the_selected_device() {
    let daemon = observing(|_| {
        let context = json!({
            "deviceId": "ios:one",
            "sessionId": "session-ios:one",
            "sessionGeneration": 1,
            "surface": "home",
            "visibleApplicationIds": [],
            "health": "healthy",
            "metrics": { "eventCount": 0, "pullCount": 0, "recoveryCount": 0, "ignoredObservationCount": 0 },
            "metadata": metadata(),
        });
        Observation::of([value(context, 2)])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let output = wait(&mut server, json!({ "topic": "applicationContext", "deviceId": "ios:one" })).await;
    assert_eq!(output["revision"], 2);
    assert_eq!(labels(&daemon), ["applicationContext ios:one"]);
}

fn permissions(status: &str) -> Value {
    json!({
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "generation": 1,
        "bundleId": "com.example.app",
        "permissions": [{
            "kind": "camera",
            "label": "Camera",
            "status": status,
            "settableStatuses": ["not_determined", "denied", "granted"],
            "nativeIdentifiers": ["kTCCServiceCamera"],
            "impacts": [{ "status": "denied", "impact": "none" }, { "status": "granted", "impact": "none" }],
        }],
        "metadata": metadata(),
    })
}

#[tokio::test]
async fn permissions_observe_the_device_and_app_and_keep_the_reading_shape() {
    let daemon = observing(|_| {
        let mut off = TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "off");
        off.retryable = true;
        Observation::of([
            value(permissions("denied"), 3),
            Element::Unavailable(off, 4),
            value(permissions("granted"), 5),
        ])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({ "topic": "permissions", "deviceId": "ios:one", "applicationId": "com.example.app" });
    let current = wait(&mut server, arguments.clone()).await;
    assert_eq!(current["value"]["state"], "available");
    assert_eq!(current["value"]["data"]["bundleID"], "com.example.app");

    let mut later = arguments;
    later["sinceRevision"] = json!(3);
    later["timeoutMs"] = json!(5_000);
    let missing = wait(&mut server, later).await;
    assert_eq!(missing["changed"], true);
    assert_eq!(missing["revision"], 4);
    assert_eq!(missing["value"]["state"], "unavailable");
    assert!(missing["value"].get("data").is_none());
    assert_eq!(missing["value"]["error"]["code"], "daemon_unavailable");
    assert_eq!(labels(&daemon), ["permissions ios:one com.example.app"; 2]);
}

async fn refused(arguments: Vec<Value>) {
    let daemon = FakeDaemon::new(Handlers::default());
    let mut server = Server::start(daemon.clone(), None).await;
    for arguments in arguments {
        server.call(TOOL, arguments.clone()).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn permissions_require_the_application_and_only_some_topics_take_it() {
    refused(vec![
        json!({ "topic": "permissions", "deviceId": "ios:one" }),
        json!({ "topic": "permissions", "deviceId": "ios:one", "applicationId": "" }),
        json!({ "topic": "devices", "applicationId": "com.example.app" }),
        json!({ "topic": "applicationContext", "deviceId": "ios:one", "applicationId": "com.example.app" }),
    ])
    .await;
}

#[tokio::test]
async fn each_screen_and_tool_topic_waits_on_its_reading_with_its_parameters() {
    let daemon = observing(|_| Observation::of([unavailable(TrailClientErrorCode::CapabilityUnavailable, 5)]));
    let mut server = Server::start(daemon.clone(), None).await;
    let cases = [
        (
            json!({ "topic": "perception", "applicationId": "com.example.app", "intervalMs": 500 }),
            "perception ios:one com.example.app 500",
        ),
        (
            json!({ "topic": "accessibilityTree", "detail": "full", "include": ["system", "keyboard"] }),
            "accessibilityTree ios:one full - keyboard,system -",
        ),
        (json!({ "topic": "fold" }), "fold ios:one"),
        (json!({ "topic": "performance", "processId": 42 }), "performance ios:one - 42"),
        (
            json!({ "topic": "simulatorServices", "applicationId": "com.example.app" }),
            "simulatorServices ios:one com.example.app",
        ),
        (json!({ "topic": "accessibilitySettings", "mode": "fast" }), "accessibilitySettings ios:one fast"),
        (json!({ "topic": "reactNative", "applicationId": "com.example.app" }), "reactNative ios:one com.example.app"),
        (json!({ "topic": "networkTraffic" }), "networkTraffic ios:one"),
        (json!({ "topic": "biometricEnrollment" }), "biometricEnrollment ios:one"),
        (json!({ "topic": "applications" }), "applications ios:one"),
        (json!({ "topic": "regional" }), "regional ios:one"),
        (json!({ "topic": "rotationLock" }), "rotationLock ios:one"),
    ];
    for (mut arguments, expected) in cases {
        arguments["deviceId"] = json!("ios:one");
        let output = wait(&mut server, arguments).await;
        assert_eq!(output["revision"], 5, "{expected}");
        assert_eq!(output["value"]["state"], "unavailable", "{expected}");
        assert_eq!(output["value"]["error"]["code"], "capability_unavailable", "{expected}");
        assert_eq!(labels(&daemon).last().map(String::as_str), Some(expected));
    }
    assert_eq!(labels(&daemon).len(), 12);
}

#[tokio::test]
async fn the_screen_gate_carries_three_readings_and_captures_and_the_command_link_take_no_device() {
    let daemon = observing(|label| {
        let element = match label {
            "captures" => value(json!({ "captures": [], "metadata": metadata() }), 2),
            "commandLink" => value(
                json!({
                    "location": "/tmp/bin/trail",
                    "state": "points_to_another_trail",
                    "target": "/Applications/Trail.app/Contents/MacOS/trail",
                    "targetExists": true,
                    "targetVersion": "1.2.0",
                    "channel": "app",
                }),
                4,
            ),
            _ => value(
                json!({
                    "protectedScreen": {
                        "deviceId": "ios:one",
                        "sessionId": "s1",
                        "generation": 1,
                        "captureShowsProtectedScreens": false,
                        "metadata": metadata(),
                    },
                    "deviceLock": { "unavailable": "no Session" },
                    "biometricPrompt": {
                        "deviceId": "ios:one",
                        "sessionId": "s1",
                        "generation": 1,
                        "active": true,
                        "modality": "face",
                        "purpose": "authentication",
                        "metadata": metadata(),
                    },
                }),
                8,
            ),
        };
        Observation::of([element])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let gate = wait(&mut server, json!({ "topic": "screenGate", "deviceId": "ios:one" })).await;
    assert_eq!(gate["value"]["protectedScreen"]["state"], "available");
    assert_eq!(gate["value"]["deviceLock"]["state"], "unavailable");
    assert_eq!(gate["value"]["biometricPrompt"]["data"]["active"], true);

    let captures = wait(&mut server, json!({ "topic": "captures" })).await;
    assert_eq!(captures["revision"], 2);
    assert_eq!(captures["value"]["captures"], json!([]));

    let link = wait(&mut server, json!({ "topic": "commandLink" })).await;
    assert_eq!(link["revision"], 4);
    assert_eq!(link["value"]["state"], "points_to_another_trail");
    assert_eq!(link["value"]["targetVersion"], "1.2.0");
    assert_eq!(link["value"]["targetExists"], true);
    assert_eq!(labels(&daemon), ["screenGate ios:one", "captures", "commandLink"]);
}

#[tokio::test]
async fn the_screen_and_tool_topics_refuse_arguments_they_do_not_take() {
    refused(vec![
        json!({ "topic": "perception", "deviceId": "ios:one" }),
        json!({ "topic": "reactNative", "deviceId": "ios:one" }),
        json!({ "topic": "fold", "deviceId": "ios:one", "applicationId": "com.example.app" }),
        json!({ "topic": "captures", "deviceId": "ios:one" }),
        json!({ "topic": "commandLink", "deviceId": "ios:one" }),
        json!({ "topic": "perception", "deviceId": "ios:one", "applicationId": "com.example.app", "intervalMs": 100 }),
        json!({ "topic": "fold", "deviceId": "ios:one", "intervalMs": 500 }),
        json!({ "topic": "fold", "deviceId": "ios:one", "detail": "full" }),
        json!({ "topic": "perception", "deviceId": "ios:one", "applicationId": "com.example.app",
                "include": ["keyboard"] }),
        json!({ "topic": "applications", "deviceId": "ios:one", "processId": 12 }),
        json!({ "topic": "performance", "deviceId": "ios:one", "processId": 0 }),
        json!({ "topic": "fold", "deviceId": "ios:one", "mode": "fast" }),
    ])
    .await;
}

#[tokio::test]
async fn camera_observes_the_device_and_keeps_the_reading_shape() {
    let daemon = observing(|_| {
        let camera = |state: &str| {
            json!({
                "deviceId": "ios:one",
                "sessionId": "session-ios:one",
                "generation": 1,
                "healthy": true,
                "runtime": { "state": state },
                "metadata": metadata(),
            })
        };
        Observation::of([value(camera("off"), 2), value(camera("active"), 3)])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let current = wait(&mut server, json!({ "topic": "camera", "deviceId": "ios:one" })).await;
    assert_eq!(current["value"]["state"], "available");
    assert_eq!(current["value"]["data"]["runtime"]["state"], "off");

    let arguments = json!({ "topic": "camera", "deviceId": "ios:one", "sinceRevision": 2, "timeoutMs": 5_000 });
    let changed = wait(&mut server, arguments).await;
    assert_eq!(changed["changed"], true);
    assert_eq!(changed["revision"], 3);
    assert_eq!(changed["value"]["data"]["runtime"]["state"], "active");
    assert_eq!(labels(&daemon), ["camera ios:one"; 2]);
}

#[tokio::test]
async fn the_location_trip_observes_the_device_and_takes_no_application() {
    let daemon = observing(|_| {
        let trip = json!({
            "deviceId": "ios:one",
            "phase": "playing",
            "elapsedMilliseconds": 0,
            "distanceMeters": 0,
            "pathDistanceMeters": 0,
            "remainingMeters": 0,
            "fractionCompleted": 0,
            "metadata": metadata(),
        });
        Observation::of([value(trip, 9)])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let output = wait(&mut server, json!({ "topic": "locationTrip", "deviceId": "ios:one" })).await;
    assert_eq!(output["revision"], 9);
    assert_eq!(output["value"]["phase"], "playing");
    assert_eq!(labels(&daemon), ["locationTrip ios:one"]);
    for topic in ["camera", "microphone", "locationTrip"] {
        let arguments = json!({ "topic": topic, "deviceId": "ios:one", "applicationId": "com.example.app" });
        server.call(TOOL, arguments).await.refusal();
    }
    assert_eq!(labels(&daemon).len(), 1);
}

#[tokio::test]
async fn the_screen_reader_and_its_cursor_are_readings_of_the_device() {
    let daemon = observing(|label| {
        Observation::of([if label.starts_with("cursor") {
            unavailable(TrailClientErrorCode::ScreenReaderStateMismatch, 5)
        } else {
            unavailable(TrailClientErrorCode::CapabilityUnavailable, 3)
        }])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let state = wait(&mut server, json!({ "topic": "screenReader", "deviceId": "ios:one" })).await;
    assert_eq!(state["revision"], 3);
    assert_eq!(state["value"]["state"], "unavailable");
    assert_eq!(state["value"]["error"]["code"], "capability_unavailable");
    let cursor = wait(&mut server, json!({ "topic": "screenReaderCursor", "deviceId": "ios:one" })).await;
    assert_eq!(cursor["revision"], 5);
    assert_eq!(labels(&daemon), ["screenReader ios:one", "cursor ios:one"]);
    for topic in ["screenReader", "screenReaderCursor", "networkCondition", "hostCameras", "screenGeometry", "location"]
    {
        let arguments = json!({ "topic": topic, "deviceId": "ios:one", "applicationId": "com.example.app" });
        server.call(TOOL, arguments).await.refusal();
    }
    assert_eq!(labels(&daemon).len(), 2);
}

#[tokio::test]
async fn host_cameras_and_screen_geometry_wait_on_one_devices_reading() {
    let daemon = observing(|label| {
        let element = if label.starts_with("hostCameras") {
            let catalog = json!({
                "deviceId": "ios:one",
                "sessionId": "s1",
                "generation": 1,
                "catalog": { "authorization": "authorized", "devices": [], "diagnostics": [] },
                "metadata": metadata(),
            });
            value(catalog, 4)
        } else {
            let screen = json!({
                "deviceId": "ios:one",
                "geometry": {
                    "viewportInScreenPoints": { "x": 0, "y": 0, "width": 874, "height": 402 },
                    "scale": 3,
                    "orientation": "landscape",
                },
                "sessionId": "s1",
                "generation": 1,
                "capturedAtMonotonicNanoseconds": 1,
                "metadata": metadata(),
            });
            value(screen, 6)
        };
        Observation::of([element])
    });
    let mut server = Server::start(daemon.clone(), None).await;
    for (topic, revision) in [("hostCameras", 4), ("screenGeometry", 6)] {
        let output = wait(&mut server, json!({ "topic": topic, "deviceId": "ios:one" })).await;
        assert_eq!(output["revision"], revision, "{topic}");
        assert_eq!(output["value"]["state"], "available", "{topic}");
    }
    assert_eq!(labels(&daemon), ["hostCameras ios:one", "screenGeometry ios:one"]);
}

#[tokio::test]
async fn crashes_is_refused_and_points_to_the_crash_tools() {
    let mut server = Server::start(FakeDaemon::new(Handlers::default()), None).await;
    let message = server.call(TOOL, json!({ "topic": "crashes" })).await.refusal();
    assert!(message.contains("list_crashes"), "{message}");
}

#[tokio::test]
async fn a_device_on_a_global_topic_and_an_unbounded_timeout_are_invalid() {
    let maximum = trail_client_models::SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS;
    refused(vec![
        json!({ "topic": "devices", "deviceId": "ios:one" }),
        json!({ "topic": "devices", "timeoutMs": 0 }),
        json!({ "topic": "devices", "timeoutMs": maximum + 1 }),
        json!({ "topic": "unknown" }),
        json!({ "topic": "devices", "extra": true }),
    ])
    .await;
}

#[tokio::test]
async fn a_stream_failure_reaches_the_caller_as_its_typed_error() {
    let daemon = observing(|_| {
        let gone = TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "gone");
        Observation::of([Element::Fail(gone)])
    });
    let mut server = Server::start(daemon, None).await;
    let error = server.call(TOOL, json!({ "topic": "devices" })).await.error();
    assert_eq!(error["code"], "daemon_unavailable");
}
