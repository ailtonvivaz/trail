//! `trail observe <topic>` and `trail devices --follow`: one line or NDJSON object per message.

use crate::support;

use std::sync::Arc;

use async_trait::async_trait;
use futures_util::StreamExt;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use trail_api as api;
use trail_cli::environment::{DaemonEnvironment, Events, ObservationEnvironment};
use trail_client::{
    ScreenGate, TrailClientError, TrailClientErrorCode, TrailClientResult, TrailObserved, TrailObservedReading,
};
use trail_client_models::TrailProtocolVersion;

/// One scripted message of a topic. A reading topic's data is an available reading.
#[derive(Clone)]
enum Item {
    Value(Value, u64),
    Unavailable(TrailClientError, u64),
    Event(Value, u64),
    Dropped(u64),
    Resynchronized,
    Stale(TrailClientError),
    Current,
    Failure(TrailClientError),
}

struct ObserveBackend {
    harness: Harness,
    items: Vec<Item>,
    /// The stream stays open after its items, like a live connection.
    keep_open: bool,
}

impl ObserveBackend {
    fn new(items: Vec<Item>) -> Self {
        let harness = Harness::new();
        *locked(&harness.client_instance_id) = None;
        Self { harness, items, keep_open: false }
    }

    fn play<W: Send + 'static>(
        &self,
        label: String,
        map: impl Fn(Item) -> TrailClientResult<TrailObserved<W>>,
    ) -> Events<TrailObserved<W>> {
        self.harness.record(label);
        let messages: Vec<_> = self.items.iter().cloned().map(map).collect();
        let messages = futures_util::stream::iter(messages);
        if self.keep_open { Box::pin(messages.chain(futures_util::stream::pending())) } else { Box::pin(messages) }
    }

    fn state<W: DeserializeOwned + Send + 'static>(&self, label: String) -> Events<TrailObserved<W>> {
        self.play(label, |item| message(item, |value| serde_json::from_value::<W>(value).unwrap()))
    }

    fn reading<W: DeserializeOwned + Send + 'static>(
        &self,
        label: String,
    ) -> Events<TrailObserved<TrailObservedReading<W>>> {
        self.play(label, |item| match item {
            Item::Unavailable(error, revision) => {
                Ok(TrailObserved::Value { value: TrailObservedReading::Unavailable(error), revision })
            }
            item => message(item, |value| TrailObservedReading::Available(serde_json::from_value::<W>(value).unwrap())),
        })
    }
}

fn message<W>(item: Item, decode: impl Fn(Value) -> W) -> TrailClientResult<TrailObserved<W>> {
    Ok(match item {
        Item::Value(value, revision) => TrailObserved::Value { value: decode(value), revision },
        Item::Event(value, offset) => TrailObserved::Event { value: decode(value), offset },
        Item::Dropped(count) => TrailObserved::Dropped { count },
        Item::Resynchronized => TrailObserved::Resynchronized,
        Item::Stale(error) => TrailObserved::Stale(error),
        Item::Current => TrailObserved::Current,
        Item::Failure(error) => return Err(error),
        Item::Unavailable(..) => panic!("only a reading topic is unavailable"),
    })
}

impl DaemonEnvironment for ObserveBackend {}

#[async_trait]
impl ObservationEnvironment for ObserveBackend {
    fn devices(&self) -> Events<TrailObserved<api::DeviceListResponse>> {
        self.state("devices".to_owned())
    }

    fn instances(&self) -> Events<TrailObserved<api::AppInstancesResponse>> {
        self.state("instances".to_owned())
    }

    fn sessions(&self) -> Events<TrailObserved<api::ObserveSessionsValue>> {
        self.state("sessions".to_owned())
    }

    fn application_context(&self, device_id: &str) -> Events<TrailObserved<api::ApplicationContextResponse>> {
        // The context answers for whichever device was asked.
        let device = device_id.to_owned();
        self.play(device.clone(), move |item| {
            message(item, |mut value| {
                value["deviceId"] = json!(device);
                serde_json::from_value(value).unwrap()
            })
        })
    }

    fn crashes(&self) -> Events<TrailObserved<api::ObserveCrashesEvent>> {
        self.state("crashes".to_owned())
    }

    fn captures(&self) -> Events<TrailObserved<api::CaptureListResponse>> {
        self.state("captures".to_owned())
    }

    fn command_link(&self) -> Events<TrailObserved<api::ObserveCommandLinkValue>> {
        self.state("commandLink".to_owned())
    }

    fn toolsets(&self) -> Events<TrailObserved<api::ToolsetsResponse>> {
        self.state("toolsets".to_owned())
    }

    fn device_drivers(&self, device_id: &str) -> Events<TrailObserved<api::DeviceDriversResponse>> {
        self.state(format!("deviceDrivers {device_id}"))
    }

    fn location_trip(&self, device_id: &str) -> Events<TrailObserved<api::LocationTripStatusResponse>> {
        self.state(format!("locationTrip {device_id}"))
    }

    fn screen_reader_speech(&self, device_id: &str) -> Events<TrailObserved<api::ScreenReaderUtterance>> {
        self.state(format!("screenReaderSpeech {device_id}"))
    }

    fn permissions(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::AppPermissionsResponse>>> {
        self.reading(format!("{device_id} {application_id}"))
    }

    fn camera(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::CameraRuntimeHealthResponse>>> {
        self.reading(format!("camera {device_id}"))
    }

    fn screen_reader(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ScreenReaderStateResponse>>> {
        self.reading(format!("screenReader {device_id}"))
    }

    fn host_cameras(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::HostCameraCatalogResponse>>> {
        self.reading(format!("hostCameras {device_id}"))
    }

    fn screen_geometry(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::ScreenInfoResponse>>> {
        self.reading(format!("screenGeometry {device_id}"))
    }

    fn perception(
        &self,
        device_id: &str,
        application_id: &str,
        interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerceptionSnapshotResponse>>> {
        let interval = interval_milliseconds.map_or_else(|| "-".to_owned(), |value| value.to_string());
        self.reading(format!("perception {device_id} {application_id} {interval}"))
    }

    fn accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
        interval_milliseconds: Option<u64>,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilityTreeResponse>>> {
        let mut layers: Vec<&str> = include.iter().map(|layer| layer.as_str()).collect();
        layers.sort_unstable();
        let interval = interval_milliseconds.map_or_else(|| "-".to_owned(), |value| value.to_string());
        self.reading(format!(
            "accessibilityTree {device_id} {} {} {} {interval}",
            detail.as_str(),
            application_id.unwrap_or("-"),
            layers.join(",")
        ))
    }

    fn device_fold(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::DeviceFoldResponse>>> {
        self.reading(format!("fold {device_id}"))
    }

    fn performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<u32>,
    ) -> Events<TrailObserved<TrailObservedReading<api::PerformanceSampleResponse>>> {
        let process = process_id.map_or_else(|| "-".to_owned(), |value| value.to_string());
        self.reading(format!("performance {device_id} {} {process}", application_id.unwrap_or("-")))
    }

    fn simulator_services(
        &self,
        device_id: &str,
        bundle_id: Option<&str>,
    ) -> Events<TrailObserved<TrailObservedReading<api::SimulatorProfileResponse>>> {
        self.reading(format!("simulatorServices {device_id} {}", bundle_id.unwrap_or("-")))
    }

    fn accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> Events<TrailObserved<TrailObservedReading<api::AccessibilitySettingsResponse>>> {
        self.reading(format!("accessibilitySettings {device_id} {}", mode.as_str()))
    }

    fn react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ReactNativeStatusResponse>>> {
        self.reading(format!("reactNative {device_id} {application_id}"))
    }

    fn network_traffic(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::NetworkTrafficStateResponse>>> {
        self.reading(format!("networkTraffic {device_id}"))
    }

    fn biometric_enrollment(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::BiometricEnrollmentResponse>>> {
        self.reading(format!("biometricEnrollment {device_id}"))
    }

    fn applications(
        &self,
        device_id: &str,
    ) -> Events<TrailObserved<TrailObservedReading<api::ApplicationListResponse>>> {
        self.reading(format!("applications {device_id}"))
    }

    fn regional(&self, device_id: &str) -> Events<TrailObserved<TrailObservedReading<api::RegionalSettingsResponse>>> {
        self.reading(format!("regional {device_id}"))
    }

    fn screen_gate(&self, device_id: &str) -> Events<TrailObserved<ScreenGate>> {
        let device = device_id.to_owned();
        self.play(format!("screenGate {device_id}"), move |item| {
            message(item, |_| ScreenGate {
                protected_screen: TrailObservedReading::Available(
                    serde_json::from_value(json!({
                        "deviceId": device,
                        "sessionId": "s1",
                        "generation": 1,
                        "protectedScreen": {"kind": "lockScreen", "credential": "pin"},
                        "metadata": metadata(),
                    }))
                    .unwrap(),
                ),
                device_lock: TrailObservedReading::Unavailable(failure(
                    TrailClientErrorCode::DeviceNotReady,
                    "no Session",
                )),
                biometric_prompt: TrailObservedReading::Available(
                    serde_json::from_value(json!({
                        "deviceId": device,
                        "sessionId": "s1",
                        "generation": 1,
                        "active": false,
                        "modality": "none",
                        "metadata": metadata(),
                    }))
                    .unwrap(),
                ),
            })
        })
    }
}

command_environment!(ObserveBackend);
unused_families!(ObserveBackend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ScreenReaderEnvironment, RegionalEnvironment,
    DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> Value {
    json!({"protocolVersion": TrailProtocolVersion::CURRENT, "correlationId": "corr-observe"})
}

fn failure(code: TrailClientErrorCode, message: &str) -> TrailClientError {
    TrailClientError::new(code, message)
}

fn devices(identifiers: &[&str]) -> Value {
    let devices: Vec<Value> = identifiers
        .iter()
        .map(|identifier| {
            json!({
                "deviceId": identifier,
                "reference": identifier,
                "platform": "ios",
                "environment": "simulator",
                "name": identifier,
                "runtime": "iOS 27.2",
                "observedState": "started",
                "bootIdentity": format!("boot-{identifier}"),
                "sessionReadiness": "ready",
                "observedMonotonicNanoseconds": 1,
            })
        })
        .collect();
    json!({"devices": devices, "diagnostics": [], "metadata": metadata()})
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

fn crash_created() -> Value {
    json!({
        "change": "created",
        "crash": {
            "id": "01JCRASH000000000000000000",
            "deviceId": "ios-simulator:fixture",
            "applicationId": "com.example.app",
            "processName": "Example",
            "pid": 42,
            "processRole": "application",
            "discovery": "live",
            "kind": "swift_fatal",
            "completeness": "provisional",
            "pendingReason": "awaiting_system_report",
            "occurredAt": "2027-01-15T08:00:00Z",
            "message": "Fatal error: boom",
            "frames": [],
        },
    })
}

fn context() -> Value {
    json!({
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "sessionGeneration": 1,
        "surface": "home",
        "health": "healthy",
        "metrics": {"eventCount": 0, "pullCount": 0, "recoveryCount": 0, "ignoredObservationCount": 0},
        "metadata": metadata(),
    })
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
            "impacts": [
                {"status": "not_determined", "impact": "none"},
                {"status": "denied", "impact": "none"},
                {"status": "granted", "impact": "none"},
            ],
        }],
        "metadata": metadata(),
    })
}

fn screen_reader_state(enabled: bool) -> Value {
    json!({
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "generation": 1,
        "state": {"enabled": enabled, "reader": "voiceOver"},
        "metadata": metadata(),
    })
}

fn host_cameras() -> Value {
    json!({
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "generation": 1,
        "catalog": {
            "authorization": "authorized",
            "devices": [{
                "id": "cam-1",
                "name": "Built-in",
                "kind": "built-in",
                "supported": true,
                "selected": true,
                "isDefault": true,
                "diagnostics": [],
            }],
            "diagnostics": [],
        },
        "metadata": metadata(),
    })
}

fn screen_info(width: u32, height: u32, orientation: &str) -> Value {
    json!({
        "deviceId": "ios:one",
        "geometry": {
            "viewportInScreenPoints": {"x": 0, "y": 0, "width": width, "height": height},
            "pixelSize": {"width": width * 3, "height": height * 3},
            "scale": 3,
            "orientation": orientation,
        },
        "sessionId": "session-ios:one",
        "generation": 1,
        "capturedAtMonotonicNanoseconds": 1,
        "metadata": metadata(),
    })
}

fn camera() -> Value {
    json!({
        "deviceId": "ios:one",
        "sessionId": "session-ios:one",
        "generation": 1,
        "healthy": true,
        "runtime": {"state": "off"},
        "metadata": metadata(),
    })
}

fn trip() -> Value {
    json!({
        "deviceId": "ios:one",
        "phase": "playing",
        "elapsedMilliseconds": 0,
        "distanceMeters": 0,
        "pathDistanceMeters": 0,
        "remainingMeters": 0,
        "fractionCompleted": 0,
        "metadata": metadata(),
    })
}

const EXPORT: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

fn captures(export_phase: &str, progress: u32) -> Value {
    let mut list = json!({
        "captures": [{
            "captureId": "clip",
            "kind": "video",
            "name": "Example",
            "formatVersion": 1,
            "phase": "ready",
            "createdAt": "1970-01-01T00:01:40Z",
            "path": "/tmp/clip.trailcapture",
            "foldable": false,
            "exports": [{
                "exportId": EXPORT,
                "phase": export_phase,
                "startedAt": "1970-01-01T00:01:40Z",
                "progress": progress,
            }],
        }],
        "metadata": metadata(),
    });
    if export_phase == "completed" {
        list["captures"][0]["exports"][0]["result"] = json!({
            "exportId": EXPORT, "captureId": "clip", "kind": "video", "path": "/tmp/clip.mp4",
            "width": 400, "height": 800, "byteCount": 5, "codec": "h264", "durationMilliseconds": 1_000, "frames": 30,
        });
    }
    list
}

fn lines(output: &str) -> Vec<&str> {
    output.lines().collect()
}

fn objects(output: &str) -> Vec<Value> {
    output.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

/// Runs a command that must succeed and returns what it printed.
async fn output_of(backend: &ObserveBackend, arguments: &[&str]) -> String {
    locked(&backend.harness.stdout).clear();
    assert_eq!(run(backend, arguments).await, 0, "{arguments:?}: {}", backend.harness.errors());
    backend.harness.output()
}

#[test]
fn observe_takes_a_topic_a_device_json_and_once() {
    let command = parsed(&["observe", "applicationContext", "--device", "ios:one", "--json", "--once"]).unwrap();
    assert!(command.starts_with("ObserveCommand {"), "{command}");
    for expected in ["topic: ApplicationContext", "device: Some(\"ios:one\")", "json: true", "once: true"] {
        assert!(command.contains(expected), "{expected}: {command}");
    }
    assert!(parsed(&["observe", "nope"]).is_err());

    let permissions = parsed(&["observe", "permissions", "--device", "ios:one", "--app", "com.example.app"]).unwrap();
    assert!(permissions.contains("topic: Permissions"), "{permissions}");
    assert!(permissions.contains("app: Some(\"com.example.app\")"), "{permissions}");
}

#[tokio::test]
async fn devices_prints_one_concise_line_per_message_until_the_stream_ends() {
    let backend = ObserveBackend::new(vec![
        Item::Value(devices(&["ios:one"]), 1),
        Item::Stale(failure(TrailClientErrorCode::DaemonUnavailable, "lost")),
        Item::Current,
        Item::Value(devices(&["ios:one", "ios:two"]), 2),
        Item::Dropped(3),
        Item::Resynchronized,
    ]);

    let output = output_of(&backend, &["observe", "devices"]).await;

    assert_eq!(
        lines(&output),
        [
            "devices rev=1 count=1: ios:one started",
            "stale: lost; reconnecting",
            "current: reconnected, nothing changed",
            "devices rev=2 count=2: ios:one started, ios:two started",
            "dropped 3 event(s): the reader was too slow",
            "resynchronized: history was lost, reload what you need",
        ]
    );
}

#[tokio::test]
async fn json_is_ndjson_with_one_typed_object_per_message() {
    let mut lost = failure(TrailClientErrorCode::DaemonUnavailable, "lost");
    lost.retryable = true;
    let backend = ObserveBackend::new(vec![
        Item::Value(devices(&["ios:one"]), 4),
        Item::Stale(lost),
        Item::Current,
        Item::Dropped(2),
        Item::Resynchronized,
    ]);

    let messages = objects(&output_of(&backend, &["observe", "devices", "--json"]).await);

    let types: Vec<&str> = messages.iter().map(|message| message["type"].as_str().unwrap()).collect();
    assert_eq!(types, ["value", "stale", "current", "dropped", "resynchronized"]);
    assert_eq!(messages[0]["revision"], 4);
    assert_eq!(messages[0]["value"]["devices"].as_array().unwrap().len(), 1);
    assert_eq!(messages[1]["error"]["code"], "daemon_unavailable");
    assert_eq!(messages[1]["error"]["retryable"], true);
    assert_eq!(messages[3]["count"], 2);
}

#[tokio::test]
async fn instances_publish_the_local_id_then_an_empty_snapshot_after_discard() {
    let id = "android-instance:0123456789abcdef0123456789abcdef";
    let backend = ObserveBackend::new(vec![
        Item::Value(
            json!({"metadata":metadata(),"instances":[{
                "deviceId":id,"applicationId":"com.example.app","platform":"android",
                "engine":"apksim","version":"1","state":"ready","offline":false,"operations":["snapshot","tap"]
            }]}),
            3,
        ),
        Item::Value(json!({"metadata":metadata(),"instances":[]}), 4),
    ]);
    let output = output_of(&backend, &["observe", "instances", "--json"]).await;
    let messages = output.lines().map(|line| serde_json::from_str::<Value>(line).unwrap()).collect::<Vec<_>>();
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["value"]["instances"][0]["deviceId"], id);
    assert_eq!(messages[1]["revision"], 4);
    assert_eq!(messages[1]["value"]["instances"], json!([]));
}

#[tokio::test]
async fn sessions_encode_as_a_sessions_list() {
    let backend = ObserveBackend::new(vec![Item::Value(json!({"snapshots": [session("ios:one")]}), 9)]);

    let output = output_of(&backend, &["observe", "sessions", "--json"]).await;

    let message: Value = serde_json::from_str(output.trim_end()).unwrap();
    assert_eq!(message["value"]["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(message["revision"], 9);
}

#[tokio::test]
async fn crashes_are_events_with_an_offset_as_json_and_as_text() {
    let backend = ObserveBackend::new(vec![Item::Event(crash_created(), 41)]);

    let output = output_of(&backend, &["observe", "crashes", "--json"]).await;
    let message: Value = serde_json::from_str(output.trim_end()).unwrap();
    assert_eq!(message["type"], "event");
    assert_eq!(message["offset"], 41);
    assert_eq!(message["event"]["change"], "created");
    assert_eq!(message["event"]["crash"]["id"], "01JCRASH000000000000000000");

    let text = output_of(&backend, &["observe", "crashes"]).await;
    assert!(text.starts_with("crashes #41 created 01JCRASH000000000000000000 "), "{text}");
    assert_eq!(lines(&text).len(), 1);
}

#[tokio::test]
async fn once_prints_the_first_value_and_exits_while_the_stream_stays_open() {
    let mut backend =
        ObserveBackend::new(vec![Item::Value(devices(&["ios:one"]), 1), Item::Value(devices(&["ios:two"]), 2)]);
    backend.keep_open = true;

    let output = output_of(&backend, &["observe", "devices", "--once"]).await;

    assert_eq!(output, "devices rev=1 count=1: ios:one started\n");
}

#[tokio::test]
async fn an_interrupt_ends_a_live_observation_successfully() {
    let mut backend = ObserveBackend::new(vec![Item::Value(devices(&["ios:one"]), 1)]);
    backend.keep_open = true;
    let interrupt = Arc::new(tokio::sync::Notify::new());
    interrupt.notify_one();
    backend.harness.interrupt = Some(interrupt);

    let output = output_of(&backend, &["observe", "devices"]).await;

    assert_eq!(output, "devices rev=1 count=1: ios:one started\n");
}

#[tokio::test]
async fn application_context_observes_the_device_option_or_variable() {
    let mut backend = ObserveBackend::new(vec![Item::Value(context(), 1)]);
    backend.harness = std::mem::take(&mut backend.harness).with_variable("TRAIL_DEVICE", "ios:environment");

    let explicit = output_of(&backend, &["observe", "applicationContext", "--device", "ios:explicit"]).await;
    output_of(&backend, &["observe", "applicationContext"]).await;
    backend.harness.variables.clear();
    output_of(&backend, &["observe", "applicationContext"]).await;

    assert_eq!(backend.harness.calls(), ["ios:explicit", "ios:environment", "@started"]);
    assert!(explicit.contains("applicationContext rev=1 device=ios:explicit: Focused: Home Screen"), "{explicit}");
}

#[tokio::test]
async fn permissions_observes_the_device_and_app_as_text_and_ndjson_readings() {
    let backend = ObserveBackend::new(vec![
        Item::Value(permissions("denied"), 1),
        Item::Unavailable(failure(TrailClientErrorCode::CapabilityUnavailable, "no session"), 2),
        Item::Value(permissions("granted"), 3),
    ]);
    let arguments = ["observe", "permissions", "--device", "ios:one", "--app", "com.example.app"];

    let text = output_of(&backend, &arguments).await;
    assert_eq!(
        lines(&text),
        [
            "permissions rev=1 device=ios:one app=com.example.app count=1: camera denied",
            "permissions rev=2 unavailable [capability_unavailable]: no session",
            "permissions rev=3 device=ios:one app=com.example.app count=1: camera granted",
        ]
    );

    let messages = objects(&output_of(&backend, &[&arguments[..], &["--json"]].concat()).await);
    let revisions: Vec<u64> = messages.iter().map(|message| message["revision"].as_u64().unwrap()).collect();
    assert_eq!(revisions, [1, 2, 3]);
    let available = &messages[0]["value"];
    assert_eq!(available["state"], "available");
    assert_eq!(available["data"]["bundleID"], "com.example.app");
    let unavailable = &messages[1]["value"];
    assert_eq!(unavailable["state"], "unavailable");
    assert!(unavailable.get("data").is_none());
    assert_eq!(unavailable["error"]["code"], "capability_unavailable");

    assert_eq!(backend.harness.calls(), ["ios:one com.example.app", "ios:one com.example.app"]);
}

#[tokio::test]
async fn screen_reader_and_speech_observe_the_device_as_text_and_ndjson() {
    let state = ObserveBackend::new(vec![
        Item::Value(screen_reader_state(false), 1),
        Item::Value(screen_reader_state(true), 2),
    ]);
    let text = output_of(&state, &["observe", "screenReader", "--device", "ios:one"]).await;
    assert_eq!(
        lines(&text),
        [
            "screenReader rev=1 device=ios:one reader=voiceOver off",
            "screenReader rev=2 device=ios:one reader=voiceOver on"
        ]
    );

    let json = output_of(&state, &["observe", "screenReader", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["state"], "available");
    assert_eq!(message["value"]["data"]["state"]["enabled"], false);

    let phrase = json!({"text": "Settings", "timestamp": "2027-01-15T08:00:00Z", "mark": 4});
    let speech = ObserveBackend::new(vec![Item::Event(phrase, 1)]);
    let spoken = output_of(&speech, &["observe", "screenReaderSpeech", "--device", "ios:one"]).await;
    assert_eq!(spoken, "screenReaderSpeech #1 mark=4 Settings\n");

    assert_eq!(state.harness.calls(), ["screenReader ios:one", "screenReader ios:one"]);
    assert_eq!(speech.harness.calls(), ["screenReaderSpeech ios:one"]);
}

#[tokio::test]
async fn host_cameras_observes_the_device_as_text_and_ndjson() {
    let backend = ObserveBackend::new(vec![
        Item::Value(host_cameras(), 1),
        Item::Unavailable(failure(TrailClientErrorCode::CapabilityUnavailable, "no camera"), 2),
    ]);

    let text = output_of(&backend, &["observe", "hostCameras", "--device", "ios:one"]).await;
    assert_eq!(
        lines(&text),
        [
            "hostCameras rev=1 device=ios:one authorization=authorized cameras=1 default=cam-1",
            "hostCameras rev=2 unavailable [capability_unavailable]: no camera",
        ]
    );

    let json = output_of(&backend, &["observe", "hostCameras", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["state"], "available");
    assert_eq!(message["value"]["data"]["catalog"]["authorization"], "authorized");
    assert_eq!(backend.harness.calls(), ["hostCameras ios:one", "hostCameras ios:one"]);
}

#[tokio::test]
async fn screen_geometry_observes_the_device_as_text_and_ndjson() {
    let backend = ObserveBackend::new(vec![
        Item::Value(screen_info(402, 874, "portrait"), 1),
        Item::Value(screen_info(874, 402, "landscape"), 2),
    ]);

    let text = output_of(&backend, &["observe", "screenGeometry", "--device", "ios:one"]).await;
    assert_eq!(
        lines(&text),
        [
            "screenGeometry rev=1 device=ios:one orientation=portrait viewport=402x874 pixels=1206x2622",
            "screenGeometry rev=2 device=ios:one orientation=landscape viewport=874x402 pixels=2622x1206",
        ]
    );

    let json = output_of(&backend, &["observe", "screenGeometry", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["state"], "available");
    assert_eq!(message["value"]["data"]["geometry"]["orientation"], "portrait");
    assert_eq!(backend.harness.calls(), ["screenGeometry ios:one", "screenGeometry ios:one"]);
}

#[tokio::test]
async fn camera_and_location_trip_observe_the_device_as_text_and_ndjson() {
    let camera_backend = ObserveBackend::new(vec![
        Item::Value(camera(), 1),
        Item::Unavailable(failure(TrailClientErrorCode::CapabilityUnavailable, "no camera"), 2),
    ]);
    let text = output_of(&camera_backend, &["observe", "camera", "--device", "ios:one"]).await;
    assert_eq!(
        lines(&text),
        [
            "camera rev=1 device=ios:one state=off healthy=true",
            "camera rev=2 unavailable [capability_unavailable]: no camera",
        ]
    );

    let json = output_of(&camera_backend, &["observe", "camera", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["state"], "available");
    assert_eq!(message["value"]["data"]["healthy"], true);

    let trip_backend = ObserveBackend::new(vec![Item::Value(trip(), 3)]);
    let location = output_of(&trip_backend, &["observe", "locationTrip", "--device", "ios:one"]).await;
    assert_eq!(location, "locationTrip rev=3 device=ios:one playing 0%\n");

    assert_eq!(camera_backend.harness.calls(), ["camera ios:one", "camera ios:one"]);
    assert_eq!(trip_backend.harness.calls(), ["locationTrip ios:one"]);
}

#[tokio::test]
async fn device_drivers_prints_who_uses_the_device_and_nobody_when_empty() {
    let driver = |client: Value, active: bool, since: u64| json!({"client": client, "active": active, "sinceMonotonicNanoseconds": since});
    let drivers = json!([
        driver(json!({"kind": "desktop", "instanceId": "desktop-1", "name": "Trail · Example"}), true, 1),
        driver(json!({"kind": "cli", "instanceId": "cli-claude-s1", "name": "Claude Code"}), false, 2),
        driver(json!({"kind": "mcp", "instanceId": "mcp-1"}), true, 3),
    ]);
    let backend = ObserveBackend::new(vec![
        Item::Value(json!({"deviceId": "ios:one", "drivers": drivers}), 4),
        Item::Value(json!({"deviceId": "ios:one", "drivers": []}), 5),
    ]);

    let text = output_of(&backend, &["observe", "deviceDrivers", "--device", "ios:one"]).await;
    assert_eq!(
        lines(&text),
        [
            "deviceDrivers rev=4 device=ios:one in use by \"Trail · Example\" (desktop), \
             \"Claude Code\" (cli, idle), mcp-1 (mcp)",
            "deviceDrivers rev=5 device=ios:one in use by nobody",
        ]
    );

    let json = output_of(&backend, &["observe", "deviceDrivers", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["deviceId"], "ios:one");
    let first = &message["value"]["drivers"][0];
    assert_eq!(first["client"]["instanceId"], "desktop-1");
    assert_eq!(first["active"], true);
}

#[tokio::test]
async fn devices_follow_reprints_the_list_on_every_change() {
    let backend = ObserveBackend::new(vec![
        Item::Value(devices(&["ios:one"]), 1),
        Item::Value(devices(&["ios:one", "ios:two"]), 2),
    ]);

    let text = output_of(&backend, &["devices", "--follow"]).await;
    assert_eq!(
        lines(&text),
        ["devices rev=1 count=1: ios:one started", "devices rev=2 count=2: ios:one started, ios:two started"]
    );

    let followed = output_of(&backend, &["devices", "list", "--follow", "--json"]).await;
    let observed = output_of(&backend, &["observe", "devices", "--json"]).await;
    assert_eq!(followed, observed);
}

#[tokio::test]
async fn each_screen_and_tool_topic_prints_its_first_reading_with_its_parameters() {
    let backend = ObserveBackend::new(vec![Item::Unavailable(
        failure(TrailClientErrorCode::CapabilityUnavailable, "not here"),
        1,
    )]);
    let cases: [(&[&str], &str); 11] = [
        (&["perception", "--app", "com.example.app", "--interval-ms", "500"], "perception ios:one com.example.app 500"),
        (
            &["accessibilityTree", "--detail", "full", "--include", "keyboard,system", "--app", "com.example.app"],
            "accessibilityTree ios:one full com.example.app keyboard,system -",
        ),
        (&["fold"], "fold ios:one"),
        (&["performance", "--pid", "42"], "performance ios:one - 42"),
        (&["simulatorServices", "--app", "com.example.app"], "simulatorServices ios:one com.example.app"),
        (&["accessibilitySettings", "--mode", "fast"], "accessibilitySettings ios:one fast"),
        (&["reactNative", "--app", "com.example.app"], "reactNative ios:one com.example.app"),
        (&["networkTraffic"], "networkTraffic ios:one"),
        (&["biometricEnrollment"], "biometricEnrollment ios:one"),
        (&["applications"], "applications ios:one"),
        (&["regional"], "regional ios:one"),
    ];
    for (arguments, expected) in cases {
        let command = [&["observe"][..], arguments, &["--device", "ios:one", "--once"]].concat();
        let text = output_of(&backend, &command).await;
        assert_eq!(text, format!("{} rev=1 unavailable [capability_unavailable]: not here\n", arguments[0]));
        assert_eq!(backend.harness.calls().last().map(String::as_str), Some(expected));

        let json = output_of(&backend, &[&command[..], &["--json"]].concat()).await;
        let message: Value = serde_json::from_str(json.trim_end()).unwrap();
        assert_eq!(message["value"]["state"], "unavailable");
        assert_eq!(message["value"]["error"]["code"], "capability_unavailable");
    }
    assert_eq!(backend.harness.calls().len(), cases.len() * 2);
}

#[tokio::test]
async fn observing_captures_follows_progress_and_completion_of_the_same_export() {
    let backend = ObserveBackend::new(vec![
        Item::Value(captures("rendering", 55), 1),
        Item::Value(captures("completed", 100), 2),
    ]);

    let text = output_of(&backend, &["observe", "captures"]).await;

    assert_eq!(
        lines(&text),
        [
            format!("captures rev=1 count=1 newest=clip video ready latestExport={EXPORT} rendering 55%"),
            format!("captures rev=2 count=1 newest=clip video ready latestExport={EXPORT} completed"),
        ]
    );
}

#[tokio::test]
async fn applications_screen_gate_and_captures_print_their_values() {
    let list = json!({
        "applications": [
            {"applicationId": "com.example.app", "name": "Example App", "system": false},
            {"applicationId": "com.apple.Preferences", "name": "Settings", "system": true},
        ],
        "selectedApplicationId": "com.example.app",
        "metadata": metadata(),
    });
    let applications = ObserveBackend::new(vec![Item::Value(list, 3)]);
    // The gate is composed by the fake; the item only carries its revision.
    let gate = ObserveBackend::new(vec![Item::Value(Value::Null, 7)]);
    let gallery = ObserveBackend::new(vec![Item::Value(json!({"captures": [], "metadata": metadata()}), 2)]);

    let text = [
        output_of(&applications, &["observe", "applications", "--device", "ios:one"]).await,
        output_of(&gate, &["observe", "screenGate", "--device", "ios:one"]).await,
        output_of(&gallery, &["observe", "captures"]).await,
    ]
    .concat();
    assert_eq!(
        lines(&text),
        [
            "applications rev=3 count=2 user=1 selected=com.example.app",
            "screenGate rev=7 protectedScreen=lockScreen lock=unavailable[device_not_ready] biometricPrompt=none",
            "captures rev=2 count=0",
        ]
    );

    let json = output_of(&gate, &["observe", "screenGate", "--device", "ios:one", "--json", "--once"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    let value = &message["value"];
    assert_eq!(value["protectedScreen"]["state"], "available");
    assert_eq!(value["deviceLock"]["state"], "unavailable");
    assert_eq!(value["biometricPrompt"]["state"], "available");

    assert_eq!(applications.harness.calls(), ["applications ios:one"]);
    assert_eq!(gate.harness.calls(), ["screenGate ios:one", "screenGate ios:one"]);
    assert_eq!(gallery.harness.calls(), ["captures"]);
}

#[tokio::test]
async fn toolsets_prints_the_enabled_toolsets_and_refuses_a_device() {
    let settings = json!({"enabled": ["basic", "logs", "device"], "metadata": metadata()});
    let backend = ObserveBackend::new(vec![Item::Value(settings, 3)]);

    let text = output_of(&backend, &["observe", "toolsets", "--once"]).await;
    assert_eq!(text, "toolsets rev=3 enabled=basic,device,logs\n");

    let json = output_of(&backend, &["observe", "toolsets", "--once", "--json"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert!(message.get("value").is_some());

    assert_eq!(run(&backend, &["observe", "toolsets", "--device", "ios:one", "--json"]).await, 1);
}

#[tokio::test]
async fn command_link_prints_where_the_terminal_link_points_and_refuses_a_device() {
    let link = json!({
        "location": "/tmp/bin/trail",
        "state": "points_here",
        "target": "/Applications/Trail.app/Contents/MacOS/trail",
        "targetExists": true,
        "targetVersion": "1.2.0",
        "channel": "app",
    });
    let backend = ObserveBackend::new(vec![Item::Value(link, 5)]);

    let text = output_of(&backend, &["observe", "commandLink", "--once"]).await;
    assert_eq!(
        text,
        "commandLink rev=5 state=points_here target=/Applications/Trail.app/Contents/MacOS/trail version=1.2.0 channel=app\n"
    );

    let json = output_of(&backend, &["observe", "commandLink", "--once", "--json"]).await;
    let message: Value = serde_json::from_str(json.trim_end()).unwrap();
    assert_eq!(message["value"]["state"], "points_here");
    assert_eq!(message["value"]["targetExists"], true);
    assert_eq!(message["value"]["channel"], "app");

    assert_eq!(run(&backend, &["observe", "commandLink", "--device", "ios:one", "--json"]).await, 1);
}

#[tokio::test]
async fn invalid_combinations_fail_with_typed_errors_before_observing() {
    let cases: [(&[&str], &str); 16] = [
        (&["observe", "devices", "--device", "ios:one", "--json"], "device"),
        (&["observe", "crashes", "--once", "--json"], "once"),
        (&["observe", "screenReaderSpeech", "--once", "--json"], "once"),
        (&["observe", "permissions", "--device", "ios:one", "--json"], "app"),
        (&["observe", "devices", "--app", "com.example.app", "--json"], "app"),
        (&["observe", "perception", "--device", "ios:one", "--json"], "app"),
        (&["observe", "reactNative", "--device", "ios:one", "--json"], "app"),
        (&["observe", "fold", "--app", "com.example.app", "--json"], "app"),
        (&["observe", "captures", "--device", "ios:one", "--json"], "device"),
        (&["observe", "perception", "--app", "com.example.app", "--interval-ms", "100", "--json"], "intervalMs"),
        (&["observe", "fold", "--interval-ms", "500", "--json"], "intervalMs"),
        (&["observe", "fold", "--detail", "full", "--json"], "detail"),
        (&["observe", "perception", "--app", "com.example.app", "--include", "keyboard", "--json"], "include"),
        (&["observe", "applications", "--pid", "12", "--json"], "pid"),
        (&["observe", "performance", "--pid", "0", "--json"], "pid"),
        (&["observe", "fold", "--mode", "fast", "--json"], "mode"),
    ];
    for (arguments, field) in cases {
        let backend = ObserveBackend::new(Vec::new());
        assert_eq!(run(&backend, arguments).await, 1, "{arguments:?}");
        let envelope = backend.harness.json();
        assert_eq!(envelope["error"]["code"], "invalid_argument", "{arguments:?}");
        let details = envelope["error"]["details"].as_array().unwrap();
        assert!(details.iter().any(|detail| detail["key"] == "field" && detail["value"] == field), "{arguments:?}");
        assert_eq!(backend.harness.calls(), Vec::<String>::new(), "{arguments:?}");
    }
}

#[tokio::test]
async fn a_stream_failure_is_reported_like_any_command_failure() {
    let gone = failure(TrailClientErrorCode::DaemonUnavailable, "gone");
    let backend = ObserveBackend::new(vec![Item::Failure(gone)]);

    assert_eq!(run(&backend, &["observe", "devices", "--json"]).await, 1);

    assert_eq!(backend.harness.json()["status"], "error");
    let errors = backend.harness.errors();
    assert!(errors.contains("error [daemon_unavailable]"), "{errors}");
}
