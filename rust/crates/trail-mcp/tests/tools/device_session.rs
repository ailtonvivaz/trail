//! The device and session tools.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    DeviceList, DeviceListBrief, DeviceLockState, DeviceModelDescriptor, DevicePowerBrief, DeviceRestartReceipt,
    DeviceStartReceipt, DeviceStopReceipt, SessionList, SessionProbeResult,
};

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};

const NAMES: [&str; 6] =
    ["list_devices", "start_device", "stop_device", "get_device_model", "list_sessions", "probe_session"];

fn test_metadata() -> Value {
    let mut wire = metadata();
    wire["correlationId"] = json!("mcp-device-session-test");
    wire
}

fn device(id: &str, state: &str) -> Value {
    let started = state == "started";
    let mut wire = json!({
        "deviceId": id,
        "reference": "11111111",
        "platform": "ios",
        "environment": "simulator",
        "name": id,
        "runtime": "iOS Test",
        "observedState": state,
        "sessionReadiness": if started { "ready" } else { "notProbed" },
        "known": false,
        "observedMonotonicNanoseconds": 100,
    });
    if started {
        wire["bootIdentity"] = json!(format!("boot-{id}"));
        wire["screenReader"] = json!({ "enabled": false, "reader": "voiceOver" });
    }
    wire
}

fn device_list(devices: Vec<Value>, not_configured: Value) -> DeviceList {
    model(json!({
        "devices": devices,
        "diagnostics": [],
        "notConfigured": not_configured,
        "configurationRequired": false,
        "metadata": test_metadata(),
    }))
}

fn session(device_id: &str) -> Value {
    json!({
        "deviceId": device_id,
        "sessionId": format!("session-{device_id}"),
        "daemonBootId": "daemon-test",
        "generation": 1,
        "bootIdentity": format!("boot-{device_id}"),
        "state": "ready",
        "readiness": "ready",
        "owners": [],
        "claims": [],
        "refcount": 0,
        "health": "healthy",
        "createdMonotonicNanoseconds": 100,
        "idleSinceMonotonicNanoseconds": 101,
        "staleReleaseCount": 0,
    })
}

/// A session with owners, claims and a last failure, so every optional the model encodes is present.
fn populated_session(device_id: &str) -> Value {
    let mut wire = session(device_id);
    wire["generation"] = json!(3);
    wire["owners"] = json!([{
        "ownerId": "owner-1",
        "clientKind": "mcp",
        "clientInstanceId": "client-1",
        "operation": "input",
        "correlationId": "correlation-1",
        "acquiredMonotonicNanoseconds": 200,
    }]);
    wire["claims"] = json!([{ "claimId": "claim-1", "kind": "input", "ownerId": "owner-1" }]);
    wire["refcount"] = json!(1);
    wire["lastFailure"] = json!("timeout");
    wire["staleReleaseCount"] = json!(2);
    wire
}

fn start_receipt(id: &str, already: bool) -> DeviceStartReceipt {
    model(json!({ "device": device(id, "started"), "alreadyStarted": already, "metadata": test_metadata() }))
}

fn stop_receipt(already: bool) -> DeviceStopReceipt {
    model(json!({ "device": device("ios:one", "stopped"), "alreadyStopped": already, "metadata": test_metadata() }))
}

fn restart_receipt(was_stopped: bool) -> DeviceRestartReceipt {
    model(json!({ "device": device("ios:one", "started"), "wasStopped": was_stopped, "metadata": test_metadata() }))
}

fn probe(session: Value) -> SessionProbeResult {
    model(json!({
        "session": session,
        "released": true,
        "roundTripMilliseconds": 1.25,
        "metadata": test_metadata(),
    }))
}

fn device_model() -> DeviceModelDescriptor {
    model(json!({
        "deviceID": "ios-simulator:duo",
        "kind": "foldable3d",
        "format": "usdz",
        "sha256": "ab".repeat(32),
        "byteCount": 5_928_473,
        "sourceRevision": "xcode-17A1:SharedFrameworks/V68.usdz@1700000000",
        "variants": ["Dark", "Light"],
        "metadata": test_metadata(),
    }))
}

fn wire<T: serde::Serialize>(value: &T) -> Value {
    serde_json::to_value(value).unwrap()
}

#[test]
fn the_catalog_order_schemas_and_annotations_are_fixed() {
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|tool| tool.name)
        .filter(|name| NAMES.contains(&name.as_str()))
        .collect();
    assert_eq!(published, NAMES);

    let devices = tool("list_devices");
    assert!(devices.annotations.read_only_hint);
    assert_eq!(devices.input_schema["additionalProperties"], false);
    assert!(
        !devices.input_schema["required"].as_array().is_some_and(|required| required.contains(&json!("operation")))
    );

    let (start, power) = (tool("start_device"), tool("stop_device"));
    assert!(!start.annotations.destructive_hint);
    assert!(start.annotations.idempotent_hint);
    assert!(!power.annotations.read_only_hint);
    // stop and restart end the device's Session for every client.
    assert!(power.annotations.destructive_hint);
    assert!(!power.annotations.idempotent_hint);
    let branches = power.input_schema["oneOf"].as_array().unwrap();
    assert_eq!(branches.len(), 2);
    assert!(branches.iter().all(|branch| branch["additionalProperties"] == false));
    // One closed shape each (no detail).
    let listed = devices.output_schema.unwrap();
    assert!(listed.get("anyOf").is_none());
    assert_eq!(listed["additionalProperties"], false);
    assert!(listed["properties"].get("devices").is_some());
    let changed = power.output_schema.unwrap();
    assert!(changed.get("anyOf").is_none());
    assert_eq!(changed["additionalProperties"], false);

    for name in &NAMES[3..] {
        let tool = tool(name);
        let hints = tool.annotations;
        assert!(hints.read_only_hint && hints.idempotent_hint, "{name}");
        assert!(!hints.destructive_hint && !hints.open_world_hint, "{name}");
        assert_eq!(tool.input_schema["$schema"], trail_mcp::schema::DIALECT);
        assert_eq!(tool.input_schema["additionalProperties"], false);
        let output = tool.output_schema.unwrap();
        assert_eq!(output["$schema"], trail_mcp::schema::DIALECT);
        assert_eq!(output["additionalProperties"], false);
    }

    let input = tool("probe_session").input_schema;
    let names: Vec<&String> = input["properties"].as_object().unwrap().keys().collect();
    assert_eq!(names, ["deviceId"]);
    assert!(input.get("required").is_none());
}

#[tokio::test]
async fn devices_and_sessions_dispatch_once_and_keep_their_outputs() {
    let list = device_list(vec![device("ios:one", "started"), device("ios:two", "stopped")], json!([]));
    let sessions: SessionList = model(json!({ "sessions": [session("ios:one")], "metadata": test_metadata() }));
    let daemon = FakeDaemon::new(Handlers {
        devices: Some(Box::new({
            let list = list.clone();
            move |_| Ok(list.clone())
        })),
        sessions: Some(Box::new({
            let sessions = sessions.clone();
            move |_| Ok(sessions.clone())
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let devices = server.call("list_devices", json!({})).await;
    let listed = server.call("list_sessions", json!({})).await;
    let brief = DeviceListBrief::new(&list, &std::collections::BTreeMap::<String, DeviceLockState>::new());
    assert_eq!(devices.output(), &wire(&brief));
    assert_eq!(listed.output(), &wire(&sessions));
    assert_eq!(daemon.invocations(), [Invocation::Devices, Invocation::Sessions]);
}

#[tokio::test]
async fn the_brief_device_list_leaves_out_ids_runtime_and_boot_identity() {
    let daemon = FakeDaemon::new(Handlers {
        devices: Some(Box::new(|_| Ok(device_list(vec![device("ios:one", "started")], json!([]))))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    let result = server.call("list_devices", json!({})).await;
    let text = result.output().to_string();
    for forbidden in ["bootIdentity", "deviceId", "runtime", "metadata", "com.apple.CoreSimulator"] {
        assert!(!text.contains(forbidden), "{forbidden} in {text}");
    }
    let first = &result.output()["devices"][0];
    assert_eq!(first["ref"], "11111111");
    assert_eq!(first["name"], "ios:one");
    assert!(first.get("lock").is_none());

    server.call("list_devices", json!({ "detail": "full" })).await.refusal();
}

fn powering() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        start_device: Some(Box::new(|_| Ok(start_receipt("ios:one", false)))),
        stop_device: Some(Box::new(|_| Ok(stop_receipt(true)))),
        restart_device: Some(Box::new(|_| Ok(restart_receipt(false)))),
        ..Handlers::default()
    })
}

#[tokio::test]
async fn start_and_stop_take_an_explicit_selector_never_the_environment() {
    let daemon = powering();
    let mut server = Server::start(daemon.clone(), Some("ios:environment")).await;
    let start = server.call("start_device", json!({ "deviceId": "7639d677" })).await;
    let stop = server.call("stop_device", json!({ "operation": "stop", "deviceId": "iPhone" })).await;
    let restart = server.call("stop_device", json!({ "operation": "restart", "deviceId": "Pixel" })).await;
    server.call("stop_device", json!({ "operation": "stop" })).await.refusal();
    server.call("stop_device", json!({ "operation": "restart" })).await.refusal();
    server.call("list_devices", json!({ "deviceId": "ios:one" })).await.refusal();

    assert_eq!(start.output(), &wire(&DevicePowerBrief::from(&start_receipt("ios:one", false))));
    assert_eq!(stop.output(), &wire(&DevicePowerBrief::from(&stop_receipt(true))));
    assert_eq!(restart.output(), &wire(&DevicePowerBrief::from(&restart_receipt(false))));
    assert_eq!(
        daemon.invocations(),
        [
            Invocation::StartDevice { device_id: "7639d677".into(), cold_boot: false },
            Invocation::StopDevice { device_id: "iPhone".into() },
            Invocation::RestartDevice { device_id: "Pixel".into() },
        ]
    );
}

#[tokio::test]
async fn start_device_forwards_cold_boot() {
    let daemon = powering();
    let mut server = Server::start(daemon.clone(), Some("ios:environment")).await;
    server.call("start_device", json!({ "deviceId": "Pixel", "coldBoot": true })).await.output();
    assert_eq!(daemon.invocations(), [Invocation::StartDevice { device_id: "Pixel".into(), cold_boot: true }]);
}

#[tokio::test]
async fn get_device_model_returns_only_the_descriptor_and_requires_a_device() {
    let daemon = FakeDaemon::new(Handlers {
        resolve_device_model: Some(Box::new(|_| Ok(device_model()))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), Some("ios:environment")).await;
    let result = server.call("get_device_model", json!({ "deviceId": "Duo" })).await;
    let output = result.output().as_object().unwrap();
    assert_eq!(output["deviceId"], "ios-simulator:duo");
    assert_eq!(output["sha256"], json!("ab".repeat(32)));
    assert_eq!(output["byteCount"], 5_928_473);
    assert_eq!(output["kind"], "foldable3d");
    assert_eq!(output["format"], "usdz");
    let mut keys: Vec<&str> = output.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["byteCount", "deviceId", "format", "kind", "metadata", "sha256", "sourceRevision", "variants"]);
    // The environment device never stands in for an explicit one.
    server.call("get_device_model", json!({})).await.refusal();
    assert_eq!(daemon.invocations(), [Invocation::ResolveDeviceModel { device_id: "Duo".into() }]);
}

#[tokio::test]
async fn every_device_output_conforms_to_its_closed_schema() {
    let daemon = FakeDaemon::new(Handlers {
        devices: Some(Box::new(|_| {
            let setup = json!([{ "adapterId": "android", "platform": "android", "reason": "android_sdk_not_found" }]);
            Ok(device_list(vec![device("ios:one", "started")], setup))
        })),
        start_device: Some(Box::new(|_| Ok(start_receipt("ios:one", true)))),
        stop_device: Some(Box::new(|_| Ok(stop_receipt(false)))),
        restart_device: Some(Box::new(|_| Ok(restart_receipt(true)))),
        resolve_device_model: Some(Box::new(|_| Ok(device_model()))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    for (name, arguments) in [
        ("list_devices", json!({ "operation": "list" })),
        ("start_device", json!({ "operation": "start", "deviceId": "ios:one" })),
        ("stop_device", json!({ "operation": "stop", "deviceId": "ios:one" })),
        ("stop_device", json!({ "operation": "restart", "deviceId": "ios:one" })),
        ("get_device_model", json!({ "operation": "model", "deviceId": "ios:one" })),
    ] {
        let input = tool(name).input_schema;
        assert_eq!(crate::tools::schema::violations(&arguments, &input), Vec::<String>::new(), "{name}");
        // `Server::call` checks a successful answer against the tool's output schema.
        server.call(name, arguments).await.output();
    }
}

#[tokio::test]
async fn session_outputs_conform_to_the_closed_output_schemas() {
    let daemon = FakeDaemon::new(Handlers {
        sessions: Some(Box::new(|_| {
            Ok(model(json!({ "sessions": [populated_session("ios:one")], "metadata": test_metadata() })))
        })),
        probe_session: Some(Box::new(|_| Ok(probe(populated_session("ios:one"))))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    server.call("list_sessions", json!({})).await.output();
    server.call("probe_session", json!({ "deviceId": "ios:one" })).await.output();
}

#[tokio::test]
async fn list_tools_and_the_probe_refuse_bad_arguments_before_dispatch() {
    let daemon = powering();
    let mut server = Server::start(daemon.clone(), None).await;
    for (name, arguments) in [
        ("list_devices", json!({ "secret": true })),
        ("start_device", json!({ "secret": true })),
        ("probe_session", json!({ "deviceId": "ios:one", "secret": true })),
        ("probe_session", json!({ "deviceId": 1 })),
    ] {
        server.call(name, arguments).await.refusal();
    }
    assert_eq!(daemon.invocations(), []);
}

#[tokio::test]
async fn the_probe_selects_the_explicit_device_then_the_environments_then_the_daemons_choice() {
    let cases = [
        (json!({ "deviceId": "ios:explicit" }), Some("ios:environment"), "ios:explicit", "ios:canonical-explicit"),
        (json!({}), Some("ios:environment"), "ios:environment", "ios:canonical-environment"),
        (json!({}), None, "@started", "ios:canonical-only"),
    ];
    for (arguments, environment, selector, answered) in cases {
        let daemon = FakeDaemon::new(Handlers {
            probe_session: Some(Box::new(move |_| Ok(probe(session(answered))))),
            ..Handlers::default()
        });
        let mut server = Server::start(daemon.clone(), environment).await;
        let result = server.call("probe_session", arguments).await;
        assert_eq!(result.output(), &wire(&probe(session(answered))), "{selector}");
        assert_eq!(daemon.invocations(), [Invocation::ProbeSession { device_id: selector.into() }]);
    }
}

#[tokio::test]
async fn empty_explicit_and_environment_selectors_fail_before_dispatch() {
    for (arguments, environment) in [(json!({ "deviceId": "" }), None), (json!({}), Some(""))] {
        let daemon = powering();
        let mut server = Server::start(daemon.clone(), environment).await;
        server.call("probe_session", arguments).await.refusal();
        assert_eq!(daemon.invocations(), []);
    }
}

#[tokio::test]
async fn daemon_selector_failures_are_preserved_without_local_discovery() {
    let daemon = FakeDaemon::new(Handlers {
        probe_session: Some(Box::new(|_| {
            Err(TrailClientError::new(TrailClientErrorCode::DeviceNotFound, "No matching device."))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let error = server.call("probe_session", json!({ "deviceId": "short-ref" })).await.error();
    assert_eq!(error["code"], "device_not_found");
    assert_eq!(daemon.invocations(), [Invocation::ProbeSession { device_id: "short-ref".into() }]);
}

#[tokio::test]
async fn a_locked_devices_probe_leaves_unlocking_to_the_user() {
    let mut locked = wire(&probe(session("android:locked")));
    locked["deviceLock"] = json!("locked");
    let locked: SessionProbeResult = model(locked);
    let daemon = FakeDaemon::new(Handlers {
        probe_session: Some(Box::new({
            let locked = locked.clone();
            move |_| Ok(locked.clone())
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, None).await;
    let result = server.call("probe_session", json!({ "deviceId": "android:locked" })).await;
    assert_eq!(result.output(), &wire(&locked));
    assert_eq!(result.output()["deviceLock"], "locked");
    let text = result.text();
    assert!(text.contains("locked") && text.contains("ask the user to unlock it privately"), "{text}");
}

#[test]
fn a_device_locked_failure_gives_the_agent_trails_own_unlock_guidance() {
    let not_ready = |message: &str, reason: &str| {
        let mut error = TrailClientError::new(TrailClientErrorCode::DeviceNotReady, message);
        error.retryable = true;
        error.details = vec![TrailErrorDetail::new("reason", reason)];
        trail_mcp::result::agent_guidance(&error)
    };
    let guidance = not_ready("Daemon text never crosses MCP.", "device_locked").unwrap();
    assert!(guidance.contains("Never request, enter or store the PIN"));
    assert!(!guidance.contains("Daemon text"));
    assert_eq!(not_ready("Other.", "something_else"), None);
}
