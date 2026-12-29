//! The typed operations against a fake daemon on a loopback port of its own.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::installation::Notice;
use trail_client::lifecycle::{LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::{
    DaemonEndpoint, DaemonStatus, RunningDaemon, TrailClient, TrailClientConfiguration, TrailClientErrorCode as Code,
    TrailClientResult,
};

const DEVICE: &str = "ios-simulator:00008150-001A2B3C4D5E6F70";
const PHYSICAL: &str = "android-device:TESTSERIAL01";

/// What the daemon answers to one request: the status and the JSON body.
type Answer = (u16, Value);
type Route = Box<dyn Fn(&str, &Value) -> Answer + Send + Sync>;

#[derive(Debug, Clone)]
struct Received {
    path: String,
    body: Value,
}

struct FakeDaemon {
    host: String,
    received: Arc<Mutex<Vec<Received>>>,
}

impl FakeDaemon {
    async fn start(route: impl Fn(&str, &Value) -> Answer + Send + Sync + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let received: Arc<Mutex<Vec<Received>>> = Arc::default();
        let route: Arc<Route> = Arc::new(Box::new(route));
        let log = received.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve(stream, route.clone(), log.clone()));
            }
        });
        Self { host, received }
    }

    fn paths(&self) -> Vec<String> {
        self.received.lock().unwrap().iter().map(|request| request.path.clone()).collect()
    }

    fn bodies(&self, path: &str) -> Vec<Value> {
        let received = self.received.lock().unwrap();
        received.iter().filter(|request| request.path == path).map(|request| request.body.clone()).collect()
    }

    fn client(&self) -> (TrailClient, Arc<Lifecycle>) {
        let lifecycle = Arc::new(Lifecycle { host: self.host.clone(), calls: Mutex::default() });
        let configuration = TrailClientConfiguration::new(std::env::temp_dir().join("trail-facade-unused"), None);
        let client = TrailClient::with_lifecycle(configuration, ClientKind::Cli, "cli-test", lifecycle.clone());
        (client, lifecycle)
    }
}

async fn serve(mut stream: TcpStream, route: Arc<Route>, log: Arc<Mutex<Vec<Received>>>) {
    let mut buffer = Vec::new();
    loop {
        let (head, body) = loop {
            if let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
                let length = head
                    .lines()
                    .find_map(|line| line.to_lowercase().strip_prefix("content-length:")?.trim().parse().ok())
                    .unwrap_or(0usize);
                if buffer.len() >= end + 4 + length {
                    let body = serde_json::from_slice(&buffer[end + 4..end + 4 + length]).unwrap_or(Value::Null);
                    buffer.drain(..end + 4 + length);
                    break (head, body);
                }
            }
            let mut chunk = [0; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(count) => buffer.extend_from_slice(&chunk[..count]),
            }
        };
        let path = head.split_whitespace().nth(1).unwrap_or_default().to_owned();
        let (status, answer) = route(&path, &body);
        log.lock().unwrap().push(Received { path, body });
        let answer = answer.to_string();
        let response = format!(
            "HTTP/1.1 {status} Status\r\nContent-Length: {}\r\nX-Trail-Protocol-Version: {}\r\n\r\n{answer}",
            answer.len(),
            ProtocolVersion::CURRENT
        );
        if stream.write_all(response.as_bytes()).await.is_err() {
            return;
        }
    }
}

struct Lifecycle {
    host: String,
    calls: Mutex<Vec<&'static str>>,
}

impl Lifecycle {
    fn calls(&self) -> Vec<&'static str> {
        self.calls.lock().unwrap().clone()
    }

    fn state(&self) -> LoadedDaemonState {
        let registry = serde_json::from_value(json!({
            "schemaVersion": 1,
            "protocolVersion": ProtocolVersion::CURRENT,
            "pid": 1,
            "processStartIdentity": "darwin:1:100:1",
            "daemonBootId": "boot",
            "baseUrl": format!("http://{}", self.host),
            "canonicalHost": self.host,
            "tokenRelativePath": "credentials/boot.token",
            "createdAt": "2026-08-07T12:00:00Z",
            "readyAt": "2026-08-07T12:00:01Z",
        }))
        .unwrap();
        let endpoint = DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: "secret".to_owned(),
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        };
        LoadedDaemonState { registry, endpoint, notice: None::<Notice> }
    }
}

#[async_trait]
impl TrailClientDaemonLifecycle for Lifecycle {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Running(RunningDaemon {
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            base_url: format!("http://{}", self.host),
            protocol_version: ProtocolVersion::CURRENT,
            product_version: None,
            executable: None,
        })
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        self.calls.lock().unwrap().push("ensure");
        Ok(self.state())
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        self.calls.lock().unwrap().push("existing");
        Ok(Some(self.state()))
    }
}

fn metadata() -> Value {
    json!({ "protocolVersion": ProtocolVersion::CURRENT, "correlationId": "corr-facade" })
}

fn device(id: &str, environment: &str, name: &str, state: &str) -> Value {
    json!({
        "deviceId": id,
        "reference": "d1",
        "platform": if id.starts_with("ios") { "ios" } else { "android" },
        "environment": environment,
        "name": name,
        "runtime": "iOS 27.2",
        "observedState": state,
        "sessionReadiness": "notProbed",
        "observedMonotonicNanoseconds": 45_000_000,
    })
}

fn devices() -> Value {
    json!({
        "devices": [
            device(DEVICE, "simulator", "Ada's iPhone", "started"),
            device(PHYSICAL, "physical", "Grace's Pixel", "started"),
        ],
        "diagnostics": [],
        "metadata": metadata(),
    })
}

fn stopped() -> Value {
    json!({
        "device": device(DEVICE, "simulator", "Ada's iPhone", "stopped"),
        "alreadyStopped": false,
        "metadata": metadata(),
    })
}

fn failure(code: &str) -> Value {
    json!({
        "ok": false,
        "error": {
            "code": code,
            "message": "The device did not answer.",
            "retryable": false,
            "correlationId": "corr-refused",
            "details": [],
            "causes": [],
        },
    })
}

/// Devices to list, a daemon that accepts its shutdown, and a stop that fails `failures` times.
async fn shutting_down(failures: usize) -> FakeDaemon {
    let failed = Mutex::new(0);
    FakeDaemon::start(move |path, _| match path {
        "/v0/devices" => (200, devices()),
        "/v0/device-stops" => {
            let mut failed = failed.lock().unwrap();
            if *failed < failures {
                *failed += 1;
                (503, failure("host_transport_unavailable"))
            } else {
                (200, stopped())
            }
        }
        _ => (200, json!({ "accepted": true, "daemonBootId": "boot", "metadata": metadata() })),
    })
    .await
}

fn stopped_devices(daemon: &FakeDaemon) -> Vec<Value> {
    daemon.bodies("/v0/device-stops").into_iter().map(|body| body["deviceId"].clone()).collect()
}

fn shutdowns(daemon: &FakeDaemon) -> usize {
    daemon.paths().iter().filter(|path| path.contains("shutdown")).count()
}

#[tokio::test]
async fn shutting_down_with_devices_stops_the_virtual_ones_and_leaves_physical_devices_on() {
    let daemon = shutting_down(0).await;
    let (client, _) = daemon.client();
    let result = client.shutdown_daemon_and_devices(None).await.unwrap();
    assert!(result.is_some_and(|result| result.accepted));
    assert_eq!(stopped_devices(&daemon), [json!(DEVICE)]);
    assert_eq!(shutdowns(&daemon), 1);
}

#[tokio::test]
async fn a_device_whose_shutdown_fails_once_is_retried_and_the_daemon_still_stops() {
    let daemon = shutting_down(1).await;
    let (client, _) = daemon.client();
    let names: Arc<Mutex<Vec<Vec<String>>>> = Arc::default();
    let seen = names.clone();
    let progress = Arc::new(move |shutting: &[String]| seen.lock().unwrap().push(shutting.to_vec()));
    client.shutdown_daemon_and_devices(Some(progress)).await.unwrap();
    assert_eq!(stopped_devices(&daemon).len(), 2);
    assert_eq!(shutdowns(&daemon), 1);
    assert_eq!(*names.lock().unwrap(), [vec!["Ada's iPhone".to_owned()], Vec::new()]);
}

#[tokio::test]
async fn a_device_that_still_fails_is_named_and_the_daemon_stays_up() {
    let daemon = shutting_down(2).await;
    let (client, _) = daemon.client();
    let error = client.shutdown_daemon_and_devices(None).await.unwrap_err();
    assert_eq!(error.code, Code::HostTransportUnavailable);
    assert_eq!(error.message, "These devices did not shut down, so the Trail daemon is still running: Ada's iPhone.");
    assert_eq!(error.detail_value("failedDevice"), Some("Ada's iPhone"));
    assert_eq!(error.detail_value("failedDeviceId"), Some(DEVICE));
    assert_eq!(shutdowns(&daemon), 0);
}

#[tokio::test]
async fn an_invalid_identity_or_application_fails_before_the_daemon_is_started() {
    let daemon = FakeDaemon::start(|_, _| (500, failure("internal"))).await;
    let (client, lifecycle) = daemon.client();
    let error = client.start_device("", false).await.unwrap_err();
    assert_eq!((error.code, error.detail_value("field")), (Code::InvalidArgument, Some("deviceId")));
    let error = client.capture_perception_snapshot(DEVICE, Some("com example")).await.unwrap_err();
    assert_eq!(error.message, "The application ID is invalid.");
    let error = client.open_url(DEVICE, "/no/scheme").await.unwrap_err();
    assert_eq!(error.message, "Application URL must be absolute and include a scheme.");
    let action = trail_client_models::InputAction::Physical(trail_client_models::PhysicalInputAction::Tap {
        point: trail_client_models::NormalizedPoint::new(0.5, 0.5).unwrap(),
    });
    let error = client
        .perform_input(DEVICE, action, trail_client_models::InputCompletionPolicy::dispatch(), true, None)
        .await
        .unwrap_err();
    assert_eq!(error.message, "scrollIntoView only applies to an element action.");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn starting_a_device_sends_cold_boot_only_when_asked() {
    let daemon = FakeDaemon::start(|_, _| {
        let device = device(DEVICE, "simulator", "Ada's iPhone", "started");
        (200, json!({ "device": device, "alreadyStarted": true, "metadata": metadata() }))
    })
    .await;
    let (client, _) = daemon.client();
    assert!(client.start_device(DEVICE, false).await.unwrap().already_started);
    client.start_device(DEVICE, true).await.unwrap();
    assert_eq!(
        daemon.bodies("/v0/device-starts"),
        [json!({ "deviceId": DEVICE }), json!({ "deviceId": DEVICE, "coldBoot": true })]
    );
}

#[tokio::test]
async fn simulated_push_reports_the_app_permission_without_echoing_the_message() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "operation": "send_push",
                "applicationId": "com.example.app",
                "deviceId": PHYSICAL,
                "notificationsAllowed": false,
                "metadata": metadata(),
            }),
        )
    })
    .await;
    let (client, _) = daemon.client();
    let action = trail_client::NotificationAction::SendPush {
        application_id: "com.example.app".into(),
        title: Some("Order".into()),
        body: None,
        data: Some([("order".into(), "42".into())].into()),
        payload: None,
    };
    let receipt = client.perform_notification(PHYSICAL, action).await.unwrap();
    assert_eq!(
        serde_json::to_value(&receipt).unwrap(),
        json!({
            "operation": "send_push", "applicationId": "com.example.app", "deviceId": PHYSICAL, "notificationsAllowed": false
        })
    );
    assert!(receipt.text().contains("Notifications are off"));
    let sent = &daemon.bodies("/v0/notification-operations")[0];
    assert_eq!(sent["operation"], "send_push");
    assert_eq!(sent["applicationId"], "com.example.app");
    assert_eq!(sent["data"], json!({"order":"42"}));
    assert_eq!(sent["title"], "Order");
}

#[tokio::test]
async fn simulator_acceptance_does_not_claim_app_delivery_or_permission() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "operation":"send_push", "applicationId":"com.example.app", "deviceId":DEVICE, "metadata":metadata()
            }),
        )
    })
    .await;
    let (client, _) = daemon.client();
    let action = trail_client::NotificationAction::SendPush {
        application_id: "com.example.app".into(),
        title: None,
        body: None,
        data: None,
        payload: Some([("aps".into(), json!({"alert":"Order ready"})), ("order".into(), json!({"id":42}))].into()),
    };
    let receipt = client.perform_notification(DEVICE, action).await.unwrap();
    let sent = &daemon.bodies("/v0/notification-operations")[0];
    assert_eq!(sent["payload"], json!({"aps":{"alert":"Order ready"}, "order":{"id":42}}));
    for field in ["title", "body", "data"] {
        assert!(sent.get(field).is_none());
    }
    assert_eq!(
        serde_json::to_value(&receipt).unwrap(),
        json!({"operation":"send_push", "applicationId":"com.example.app", "deviceId":DEVICE})
    );
    assert_eq!(
        receipt.text(),
        "The iOS Simulator accepted the push for com.example.app. Check the app or screen to confirm delivery."
    );
}

#[tokio::test]
async fn a_push_requires_confirmation_for_the_same_operation_and_app() {
    for (operation, target, device) in [
        ("send_push", Some("com.example.other"), DEVICE),
        ("send_push", None, DEVICE),
        ("open_notifications", Some("com.example.app"), DEVICE),
        ("send_push", Some("com.example.app"), " "),
    ] {
        let daemon = FakeDaemon::start(move |_, _| {
            let mut response = json!({"operation":operation,"deviceId":device,"metadata":metadata()});
            if let Some(app) = target {
                response["applicationId"] = json!(app);
            }
            (200, response)
        })
        .await;
        let (client, _) = daemon.client();
        let action = trail_client::NotificationAction::SendPush {
            application_id: "com.example.app".into(),
            title: Some("Order ready".into()),
            body: None,
            data: None,
            payload: None,
        };
        let error = client.perform_notification("@started", action).await.unwrap_err();
        assert_eq!(error.code, Code::ProtocolMismatch);
    }
}

#[tokio::test]
async fn an_install_forwards_the_standardized_path() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "operation": "install",
                "deviceId": DEVICE,
                "sessionId": "session-1",
                "generation": 1,
                "sequence": 1,
                "metadata": metadata(),
            }),
        )
    })
    .await;
    let (client, _) = daemon.client();
    client.install_application(DEVICE, Path::new("/Users/dev/build/../Example.apk")).await.unwrap();
    let sent = &daemon.bodies("/v0/application-operations")[0];
    assert_eq!(sent["bundlePath"], json!(std::path::absolute("/Users/dev/Example.apk").unwrap()));
    assert_eq!(sent["operation"], json!("install"));
    assert_eq!(sent["clientInstanceId"], json!("cli-test"));
}

#[tokio::test]
async fn a_batch_step_goes_on_the_wire_as_the_same_json_object_and_empty_secrets_are_left_out() {
    let daemon = FakeDaemon::start(|_, body| {
        let result = json!({
            "batchId": body["batchId"],
            "deviceId": DEVICE,
            "verdict": "passed",
            "startedAt": "2026-08-07T12:00:00Z",
            "steps": [],
        });
        (200, json!({ "result": result, "metadata": metadata() }))
    })
    .await;
    let (client, _) = daemon.client();
    let step = BTreeMap::from([("tap".to_owned(), json!({ "query": "Continue" }))]);
    let result = client.run_action_batch(DEVICE, &[step], &BTreeMap::new(), "batch-1", false).await.unwrap();
    assert_eq!(result.batch_id, "batch-1");
    let sent = &daemon.bodies("/v0/action-batches")[0];
    assert_eq!(sent["steps"], json!([{ "tap": { "query": "Continue" } }]));
    assert_eq!(sent.get("secrets"), None);
}

#[tokio::test]
async fn arguments_of_the_host_operations_are_refused_before_the_daemon_is_started() {
    let daemon = FakeDaemon::start(|_, _| (500, failure("internal"))).await;
    let (client, lifecycle) = daemon.client();
    let refused = [
        client.read_crash("", trail_api::CrashDetail::Summary, None).await.unwrap_err(),
        client.read_crash("crash-1", trail_api::CrashDetail::Summary, Some(Duration::from_secs(31))).await.unwrap_err(),
        client.export_crash("crash-1", "relative").await.unwrap_err(),
        client.delete_captures(&[]).await.unwrap_err(),
        client.export_log_archive(DEVICE, Some(0), "/Users/dev/logs").await.unwrap_err(),
        client.sample_performance(DEVICE, None, Some(0)).await.unwrap_err(),
        client.restore_accessibility_settings(DEVICE, &[]).await.unwrap_err(),
    ];
    let messages: Vec<&str> = refused.iter().map(|error| error.message.as_str()).collect();
    assert_eq!(
        messages,
        [
            "A crash id is required.",
            "A crash read waits at most 30 seconds.",
            "The export folder must be an absolute path.",
            "At least one Capture id is required.",
            "The log archive lookback must be at least one second.",
            "A performance process ID must be positive.",
            "Accessibility restore requires one full settings snapshot of the device.",
        ]
    );
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn a_clipboard_write_that_confirms_another_length_is_refused() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "deviceId": DEVICE,
                "sessionId": "session-1",
                "generation": 1,
                "byteCount": 1,
                "metadata": metadata(),
            }),
        )
    })
    .await;
    let (client, _) = daemon.client();
    let error = client.write_clipboard(DEVICE, "Ada").await.unwrap_err();
    assert_eq!(error.code, Code::ProtocolMismatch);
    assert_eq!(error.message, "The daemon returned a different clipboard byte count.");
}

#[tokio::test]
async fn the_scenario_schema_keeps_its_keys_sorted_and_spaced() {
    let daemon = FakeDaemon::start(|_, _| (200, json!({ "type": "object", "required": [], "$id": "a/b" }))).await;
    let (client, _) = daemon.client();
    let schema = String::from_utf8(client.scenario_schema().await.unwrap()).unwrap();
    assert_eq!(schema, "{\n  \"$id\" : \"a/b\",\n  \"required\" : [\n\n  ],\n  \"type\" : \"object\"\n}");
}

#[test]
fn an_env_file_gives_declared_variables_what_the_flags_left_out() {
    let parsed = trail_client::TrailScenarioEnvironment::parse_env_file("# note\n\nexport USER='Ada'\nCODE=a=b\n");
    let expected = BTreeMap::from([("USER".to_owned(), "Ada".to_owned()), ("CODE".to_owned(), "a=b".to_owned())]);
    assert_eq!(parsed.unwrap(), expected);
    let error = trail_client::TrailScenarioEnvironment::parse_env_file("USER=Ada\nnope").unwrap_err();
    assert_eq!(error.message, "Env file line 2 is not NAME=value.");
    let error = trail_client::TrailScenarioEnvironment::parse_assignment("=Ada").unwrap_err();
    assert_eq!(error.message, "Expected NAME=value, found \"=Ada\".");
}

#[test]
fn desktop_links_keep_an_id_whole_and_encode_the_separators() {
    use trail_client::TrailDesktopLink;
    assert_eq!(TrailDesktopLink::device(DEVICE), format!("trail://device?id={DEVICE}"));
    assert_eq!(TrailDesktopLink::pairing("a b&c"), "trail://pairing?id=a%20b%26c");
    assert_eq!(TrailDesktopLink::update_install("t"), "trail://update?install=1&token=t");
}

/// The `field` of the invalid argument `result` must be.
fn refused_field<T>(result: TrailClientResult<T>) -> String {
    let Err(error) = result else { panic!("expected an invalid argument") };
    assert_eq!(error.code, Code::InvalidArgument, "{}", error.message);
    error.detail_value("field").unwrap_or_default().to_owned()
}

#[tokio::test]
async fn icon_deep_link_and_trip_values_are_refused_before_the_daemon_is_started() {
    let daemon = FakeDaemon::start(|_, _| (500, failure("internal"))).await;
    let (client, lifecycle) = daemon.client();
    let app = "com.example.app";

    assert_eq!(refused_field(client.application_icon(DEVICE, "com.example. invalid", None).await), "applicationId");
    for revision in ["A".repeat(64), "٠".repeat(32)] {
        assert_eq!(refused_field(client.application_icon(DEVICE, app, Some(&revision)).await), "revisionHint");
    }
    assert_eq!(refused_field(client.saved_deep_links("com.example. invalid").await), "applicationId");
    assert_eq!(refused_field(client.save_deep_link(app, "  Settings  ", "exampleapp://settings").await), "name");
    assert_eq!(refused_field(client.save_deep_link(app, "Settings", "settings/profile").await), "url");
    assert_eq!(refused_field(client.delete_saved_deep_link(app, "link/one").await), "linkId");
    assert_eq!(refused_field(client.search_location_places("", None, None).await), "query");
    assert_eq!(refused_field(client.search_location_places("park", None, Some(11)).await), "limit");
    let pause = trail_api::LocationTripControlAction::Pause;
    let walking = Some(trail_api::LocationTravelMode::Walk);
    assert_eq!(refused_field(client.control_location_trip(DEVICE, pause, walking).await), "action");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn a_device_log_backfill_takes_no_application() {
    let daemon = FakeDaemon::start(|_, _| (500, failure("internal"))).await;
    let (client, lifecycle) = daemon.client();
    let scope = trail_api::LogBackfillScope::Device;
    let error = client.read_log_backfill(DEVICE, scope, Some("com.example.app"), 200, 30, None).await.unwrap_err();
    let details: Vec<(&str, &str)> =
        error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
    assert_eq!(details, [("scope", "device"), ("field", "applicationId")]);
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn an_input_that_fails_is_not_sent_again() {
    let daemon = FakeDaemon::start(|_, _| (504, failure("timeout"))).await;
    let (client, _) = daemon.client();
    let action = trail_client_models::InputAction::Physical(trail_client_models::PhysicalInputAction::Home);
    let completion = trail_client_models::InputCompletionPolicy::dispatch();
    client.perform_input(DEVICE, action, completion, false, None).await.unwrap_err();
    assert_eq!(daemon.paths().len(), 1);
}

#[tokio::test]
async fn a_camera_request_that_reaches_no_daemon_is_named_as_a_camera_failure() {
    // A port nothing listens on: the listener is dropped before the client calls.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let host = listener.local_addr().unwrap().to_string();
    drop(listener);
    let daemon = FakeDaemon { host, received: Arc::default() };
    let (client, _) = daemon.client();
    let error = client.clear_camera(DEVICE).await.unwrap_err();
    assert_eq!(error.message, "The Trail daemon could not be reached for the Camera operation.");
    assert_eq!((error.code, error.retryable), (Code::DaemonUnavailable, true));
    let error = client.read_clipboard(DEVICE).await.unwrap_err();
    assert_eq!(error.message, "The Trail daemon could not be reached.");
}
