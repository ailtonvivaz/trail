//! The requests of the microphone and network operations, and the device a selector resolves to.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, metadata};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::TrailClient;
use trail_client_models::{
    MicrophoneDriverAction, MicrophoneDriverStatus, MicrophoneSelection, NetworkFlowQueryFilter,
    NetworkProxyConfiguration, NetworkTrafficLifecycle,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const CANONICAL: &str = "ios-simulator:canonical";
const TRAFFIC_DEVICE: &str = "ios-simulator:traffic-device";
const APPLICATION: &str = "com.example.Sample";
const TRAFFIC: &str = "traffic-lifecycle-01";

async fn answering(answer: Value) -> FakeDaemon {
    FakeDaemon::start(move |_, _| (200, answer.clone())).await
}

fn client_of(daemon: &FakeDaemon, kind: ClientKind, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = kind;
    client.client_instance_id = instance.to_owned();
    client
}

fn assert_current_protocol(daemon: &FakeDaemon) {
    let version = ProtocolVersion::CURRENT.to_string();
    for request in daemon.requests() {
        assert_eq!(request.header("X-Trail-Protocol-Version"), Some(version.as_str()), "{}", request.path);
    }
}

#[tokio::test]
async fn a_microphone_read_returns_the_resolved_device_and_why_it_cannot_accept_audio() {
    let daemon = answering(json!({
        "deviceId": "android-device:TESTSERIAL01",
        "supportedSources": [],
        "unsupportedReason": "physicalDevice",
        "source": "unsupported",
        "injecting": false,
        "pending": false,
        "permission": "unavailable",
        "history": [],
    }))
    .await;
    let client = client_of(&daemon, ClientKind::Test, "test-read");

    let state = client.microphone("@started").await.unwrap();

    assert_eq!(state.device_id, "android-device:TESTSERIAL01");
    assert!(state.supported_sources.is_empty());
    assert_eq!(state.unsupported_reason.as_deref(), Some("physicalDevice"));
    assert_eq!(state.source, "unsupported");
    assert_eq!((state.injecting, state.pending), (false, false));
    assert_eq!(state.permission, "unavailable");
    assert!(state.history.is_empty());
    assert_eq!(state.application_id, None);
    assert_eq!(state.level, None);
}

#[tokio::test]
async fn a_speech_selection_keeps_the_target_voice_and_language() {
    let daemon = answering(json!({
        "deviceId": "ios:example",
        "supportedSources": ["silence", "speech"],
        "source": "speech",
        "applicationId": "com.example.app",
        "injecting": true,
        "pending": false,
        "permission": "denied",
        "history": [{ "source": "speech", "kind": "started", "timestamp": 10.25, "text": "Olá" }],
        "level": 0.25,
    }))
    .await;
    let client = client_of(&daemon, ClientKind::Cli, "test-set");
    let selection: MicrophoneSelection = serde_json::from_value(json!({
        "source": "speech", "applicationId": "com.example.app", "text": "Olá",
        "voice": "test-voice", "language": "pt-BR",
    }))
    .unwrap();

    let state = client.set_microphone(&selection, "@started").await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(
        daemon.last_body(),
        json!({
            "deviceId": "@started", "clientKind": "cli", "clientInstanceId": "test-set", "source": "speech",
            "applicationId": "com.example.app", "text": "Olá", "voice": "test-voice", "language": "pt-BR",
        })
    );
    assert_eq!(state.device_id, "ios:example");
    assert_eq!(state.supported_sources, ["silence", "speech"]);
    assert_eq!(state.source, "speech");
    assert_eq!(state.application_id.as_deref(), Some("com.example.app"));
    assert_eq!((state.injecting, state.pending), (true, false));
    assert_eq!(state.permission, "denied");
    assert_eq!(state.level, Some(0.25));
    assert_eq!(state.history.len(), 1);
    assert_eq!(state.history[0].source, "speech");
    assert_eq!(state.history[0].kind, "started");
    assert_eq!(state.history[0].timestamp, 10.25);
    assert_eq!(state.history[0].text.as_deref(), Some("Olá"));
}

#[tokio::test]
async fn a_driver_status_read_sends_the_callers_identity() {
    let daemon = answering(json!({ "status": "not_loaded", "openSimulators": [], "simulatorsWithoutSound": [] })).await;
    let client = client_of(&daemon, ClientKind::Cli, "test-driver");

    let state = client.microphone_driver().await.unwrap();

    assert_eq!(state.status, MicrophoneDriverStatus::NotLoaded);
    assert!(state.open_simulators.is_empty());
    assert!(state.simulators_without_sound.is_empty());
    assert_eq!(daemon.last_body(), json!({ "clientKind": "cli", "clientInstanceId": "test-driver" }));
}

#[tokio::test]
async fn driver_changes_send_their_action_and_restart_choice_and_return_the_state_after_the_change() {
    let simulator = json!({ "deviceId": "ios-simulator:A", "name": "iPhone A" });
    let daemon = answering(json!({
        "status": "installed",
        "openSimulators": [simulator],
        "simulatorsWithoutSound": [simulator],
    }))
    .await;
    let client = client_of(&daemon, ClientKind::Cli, "test-install");

    let confirmed = Some(vec!["ios-simulator:A".to_owned()]);
    let installed = client.change_microphone_driver(MicrophoneDriverAction::Install, true, confirmed).await.unwrap();
    client.change_microphone_driver(MicrophoneDriverAction::Remove, false, None).await.unwrap();

    assert_eq!(installed.status, MicrophoneDriverStatus::Installed);
    for simulators in [&installed.open_simulators, &installed.simulators_without_sound] {
        let named: Vec<(&str, &str)> =
            simulators.iter().map(|simulator| (simulator.device_id.as_str(), simulator.name.as_str())).collect();
        assert_eq!(named, [("ios-simulator:A", "iPhone A")]);
    }
    let bodies: Vec<Value> = daemon.requests().into_iter().map(|request| request.body).collect();
    assert_eq!(bodies[0]["action"], "install");
    assert_eq!(bodies[1]["action"], "remove");
    assert_eq!(bodies[0]["restartSimulators"], true);
    assert_eq!(bodies[1].get("restartSimulators"), None);
    assert_eq!(bodies[0]["confirmedSimulatorIds"], json!(["ios-simulator:A"]));
    assert_eq!(bodies[1].get("confirmedSimulatorIds"), None);
}

fn flows(operation: &str) -> Value {
    json!({
        "deviceId": "ios-simulator:flow-device",
        "trafficId": "traffic-flow",
        "operation": operation,
        "active": true,
        "droppedEventCount": 0,
        "flows": [{
            "flowId": "flow-1", "observedAt": "2026-08-07T12:00:00Z", "method": "GET", "status": 200,
            "eventKinds": ["request", "response"],
        }],
        "events": [],
        "schemas": [],
        "metadata": metadata(),
    })
}

#[tokio::test]
async fn a_flow_query_maps_the_exact_request_identity_and_the_bounded_response() {
    let daemon = answering(flows("detail")).await;
    let client = client_of(&daemon, ClientKind::Mcp, "mcp-flow");

    let result = client
        .query_network_flows(
            Some("ios-simulator:flow-device"),
            "traffic-flow",
            trail_api::NetworkFlowQueryOperation::Detail,
            Some("flow-1"),
            20,
            NetworkFlowQueryFilter::default(),
        )
        .await
        .unwrap();

    assert_eq!(result.operation.as_str(), "detail");
    assert_eq!(result.flows.first().and_then(|flow| flow.method.as_deref()), Some("GET"));
    assert_eq!(result.flows.first().and_then(|flow| flow.status), Some(200));
    let body = daemon.last_body();
    assert_eq!(body["trafficId"], "traffic-flow");
    assert_eq!(body["operation"], "detail");
    assert_eq!(body["flowId"], "flow-1");
    assert_eq!(body["limit"], 20);
    assert_eq!(body["clientKind"], "mcp");
    assert_eq!(body.get("host"), None);
    assert_eq!(body.get("status"), None);
}

#[tokio::test]
async fn a_flow_list_sends_the_filters_and_omits_the_device_when_only_the_traffic_is_known() {
    let daemon = answering(flows("list")).await;
    let client = client_of(&daemon, ClientKind::Cli, "cli-flow");
    let filter = NetworkFlowQueryFilter {
        host: Some("api.example.com".to_owned()),
        method: Some("POST".to_owned()),
        status: Some("5xx".to_owned()),
        route: Some("/v1".to_owned()),
    };

    let operation = trail_api::NetworkFlowQueryOperation::List;
    client.query_network_flows(None, "traffic-flow", operation, None, 5, filter).await.unwrap();

    let body = daemon.last_body();
    assert_eq!(body.get("deviceId"), None);
    assert_eq!(body["host"], "api.example.com");
    assert_eq!(body["method"], "POST");
    assert_eq!(body["status"], "5xx");
    assert_eq!(body["route"], "/v1");
}

fn traffic_state(lifecycle: &str, device_id: &str) -> Value {
    json!({
        "deviceId": device_id,
        "lifecycle": lifecycle,
        "openConnectionCount": 0,
        "metadata": metadata(),
    })
}

#[tokio::test]
async fn traffic_start_state_and_stop_keep_the_operation_identity_and_the_current_protocol() {
    let daemon = FakeDaemon::start(|path, _| {
        let mut state = traffic_state("off", TRAFFIC_DEVICE);
        if path.ends_with("/network-traffic") {
            state["lifecycle"] = json!("reattach-required");
            state["trafficId"] = json!(TRAFFIC);
            state["applicationId"] = json!(APPLICATION);
            state["generation"] = json!(3);
        } else if !path.contains("stop") {
            state["lifecycle"] = json!("intercepting");
            state["verified"] = json!(true);
            state["openConnectionCount"] = json!(2);
        }
        (200, state)
    })
    .await;
    let mut client = client_of(&daemon, ClientKind::Cli, "cli-network-traffic");

    let started = client.start_network_traffic(TRAFFIC_DEVICE, APPLICATION, Some(TRAFFIC)).await.unwrap();
    client.client_kind = ClientKind::Desktop;
    client.client_instance_id = "desktop-network-traffic".to_owned();
    let status = client.network_traffic_state(TRAFFIC_DEVICE).await.unwrap();
    client.client_kind = ClientKind::Test;
    client.client_instance_id = "test-network-traffic".to_owned();
    let stopped = client.stop_network_traffic(TRAFFIC_DEVICE).await.unwrap();

    assert_current_protocol(&daemon);
    let bodies: Vec<Value> = daemon.requests().into_iter().map(|request| request.body).collect();
    assert_eq!(
        bodies,
        [
            json!({
                "deviceId": TRAFFIC_DEVICE, "applicationId": APPLICATION, "trafficId": TRAFFIC,
                "clientKind": "cli", "clientInstanceId": "cli-network-traffic",
            }),
            json!({
                "deviceId": TRAFFIC_DEVICE, "clientKind": "desktop",
                "clientInstanceId": "desktop-network-traffic",
            }),
            json!({
                "deviceId": TRAFFIC_DEVICE, "clientKind": "test", "clientInstanceId": "test-network-traffic",
            }),
        ]
    );
    assert_eq!(started.lifecycle, NetworkTrafficLifecycle::ReattachRequired);
    assert_eq!(started.traffic_id.as_deref(), Some(TRAFFIC));
    assert_eq!(started.application_id.as_deref(), Some(APPLICATION));
    assert_eq!(started.generation, Some(3));
    assert_eq!(status.lifecycle, NetworkTrafficLifecycle::Intercepting);
    assert_eq!(status.verified, Some(true));
    assert_eq!(status.open_connection_count, 2);
    assert_eq!(stopped.lifecycle, NetworkTrafficLifecycle::Off);
    assert_eq!(
        serde_json::to_value(stopped.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
}

#[tokio::test]
async fn a_traffic_selector_resolves_to_the_canonical_response_device() {
    let daemon = answering(traffic_state("intercepting", CANONICAL)).await;
    let client = client_of(&daemon, ClientKind::Test, "traffic-selector");

    let state = client.network_traffic_state("@started").await.unwrap();

    assert_eq!(state.device_id, CANONICAL);
    assert_eq!(daemon.last_body()["deviceId"], "@started");
}

/// Answers configure, clear and probe for `device_id`.
async fn proxy_daemon(device_id: &'static str) -> FakeDaemon {
    FakeDaemon::start(move |path, _| {
        let mut answer = json!({
            "deviceId": device_id, "sessionId": "session-network", "generation": 1, "metadata": metadata(),
        });
        if path.contains("clear") {
            answer["cleared"] = json!(true);
        } else if path.contains("probe") {
            answer["verified"] = json!(true);
            answer["trafficId"] = json!("traffic-01");
            answer["processId"] = json!(4_242);
        } else {
            answer["proxy"] = json!("10.0.2.2:8888");
            answer["mechanism"] = json!("trail-hooks");
            answer["caInstalled"] = json!(true);
            answer["requiresRelaunch"] = json!(true);
        }
        (200, answer)
    })
    .await
}

#[tokio::test]
async fn configure_maps_the_protocol_identity_configuration_and_result() {
    let daemon = proxy_daemon(DEVICE).await;
    let client = client_of(&daemon, ClientKind::Cli, "cli-network-01");
    let configuration = NetworkProxyConfiguration::new(
        "10.0.2.2",
        8_888,
        Some("/tmp/trail-ca.pem".to_owned()),
        "traffic-01",
        APPLICATION,
    )
    .unwrap();

    let result = client.configure_network_proxy(DEVICE, &configuration).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(
        daemon.last_body(),
        json!({
            "deviceId": DEVICE, "clientKind": "cli", "clientInstanceId": "cli-network-01", "host": "10.0.2.2",
            "port": 8888, "caCertificatePath": "/tmp/trail-ca.pem", "trafficId": "traffic-01",
            "applicationId": APPLICATION,
        })
    );
    assert_eq!(result.device_id, DEVICE);
    assert_eq!(result.proxy, "10.0.2.2:8888");
    assert_eq!(result.mechanism, "trail-hooks");
    assert!(result.ca_installed);
    assert!(result.requires_relaunch);
}

#[tokio::test]
async fn clear_and_probe_keep_their_own_identity() {
    let daemon = proxy_daemon(DEVICE).await;
    let mut client = client_of(&daemon, ClientKind::Test, "test-network-clear");

    let clear = client.clear_network_proxy(DEVICE).await.unwrap();
    client.client_instance_id = "test-network-probe".to_owned();
    let probe = client.probe_network_proxy(DEVICE, "traffic-01", APPLICATION).await.unwrap();

    assert_current_protocol(&daemon);
    let bodies: Vec<Value> = daemon.requests().into_iter().map(|request| request.body).collect();
    assert_eq!(
        bodies,
        [
            json!({ "deviceId": DEVICE, "clientKind": "test", "clientInstanceId": "test-network-clear" }),
            json!({
                "deviceId": DEVICE, "clientKind": "test", "clientInstanceId": "test-network-probe",
                "trafficId": "traffic-01", "applicationId": APPLICATION,
            }),
        ]
    );
    assert!(clear.cleared);
    assert!(probe.verified);
    assert_eq!(probe.traffic_id.as_deref(), Some("traffic-01"));
    assert_eq!(probe.process_id, Some(4_242));
}

#[tokio::test]
async fn network_selectors_resolve_to_the_canonical_response_device() {
    let daemon = proxy_daemon(CANONICAL).await;
    let client = client_of(&daemon, ClientKind::Test, "test-network-selector");
    let configuration =
        NetworkProxyConfiguration::new(NetworkProxyConfiguration::LOCAL_HOST, 8_888, None, "traffic-01", APPLICATION)
            .unwrap();

    let configured = client.configure_network_proxy("@started", &configuration).await.unwrap();
    let cleared = client.clear_network_proxy("@started").await.unwrap();
    let probed = client.probe_network_proxy("@started", "traffic-01", APPLICATION).await.unwrap();

    assert_eq!(configured.device_id, CANONICAL);
    assert_eq!(cleared.device_id, CANONICAL);
    assert_eq!(probed.device_id, CANONICAL);
}
