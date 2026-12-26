//! The provider over a scripted process: when it starts, what is sent again and what never is, and
//! how its answers join the daemon's.

use std::collections::{HashSet, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use trail_api::{self as api, ProtocolVersion};
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_client::lifecycle::{DaemonRegistry, LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::wire::{DaemonEndpoint, ForwardedRequest};
use trail_client::{DaemonStatus, TrailClientError, TrailClientResult};
use trail_ios::{IosInventory, IosProvider, IosProviderCall, IosProviderConfiguration, TOPICS};

/// A process that answers each request with the next reply; `None` closes the connection instead.
struct Process {
    host: String,
    requests: Arc<Mutex<Vec<String>>>,
}

impl Process {
    async fn start(replies: impl IntoIterator<Item = Option<(u16, &'static str)>>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let requests: Arc<Mutex<Vec<String>>> = Arc::default();
        let mut replies: VecDeque<_> = replies.into_iter().collect();
        let seen = requests.clone();
        tokio::spawn(async move {
            while let Some(reply) = replies.pop_front() {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                let mut chunk = [0; 4_096];
                while !is_whole(&request) {
                    let count = stream.read(&mut chunk).await.unwrap();
                    assert_ne!(count, 0, "the request was cut");
                    request.extend_from_slice(&chunk[..count]);
                }
                seen.lock().unwrap().push(String::from_utf8(request).unwrap());
                let Some((status, body)) = reply else { continue };
                let answer = format!(
                    "HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nX-Trail-Pixel-Width: 1206\r\n\
                     Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(answer.as_bytes()).await.unwrap();
            }
        });
        Self { host, requests }
    }

    fn requests(&self) -> Vec<String> {
        self.requests.lock().unwrap().clone()
    }
}

fn is_whole(request: &[u8]) -> bool {
    let text = String::from_utf8_lossy(request);
    let Some((head, body)) = text.split_once("\r\n\r\n") else { return false };
    let length = head.lines().find_map(|line| line.to_lowercase().strip_prefix("content-length: ")?.parse().ok());
    body.len() >= length.unwrap_or(0)
}

/// Hands out the processes in order, one for each start.
struct Lifecycle {
    hosts: Mutex<VecDeque<String>>,
    starts: AtomicUsize,
}

impl Lifecycle {
    fn new(hosts: impl IntoIterator<Item = String>) -> Arc<Self> {
        Arc::new(Self { hosts: Mutex::new(hosts.into_iter().collect()), starts: AtomicUsize::new(0) })
    }

    fn starts(&self) -> usize {
        self.starts.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl TrailClientDaemonLifecycle for Lifecycle {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Stopped
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        let count = self.starts.fetch_add(1, Ordering::SeqCst) + 1;
        let Some(host) = self.hosts.lock().unwrap().pop_front() else {
            let error = TrailError::new(TrailErrorCode::DaemonUnavailable, "No process.").detail("reason", "test_none");
            return Err(TrailClientError::from(error));
        };
        Ok(state(&host, count))
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        Ok(None)
    }
}

fn state(host: &str, count: usize) -> LoadedDaemonState {
    let boot_id = format!("boot-{count}");
    LoadedDaemonState {
        registry: DaemonRegistry {
            schema_version: 1,
            protocol_version: ProtocolVersion::CURRENT,
            pid: 1,
            process_start_identity: "start".to_owned(),
            daemon_boot_id: boot_id.clone(),
            base_url: format!("http://{host}"),
            canonical_host: host.to_owned(),
            token_relative_path: "token".to_owned(),
            created_at: time::OffsetDateTime::UNIX_EPOCH,
            ready_at: time::OffsetDateTime::UNIX_EPOCH,
            build_identity: None,
            product_version: None,
            executable: None,
        },
        endpoint: DaemonEndpoint {
            base_url: format!("http://{host}"),
            canonical_host: host.to_owned(),
            bearer_token: "secret".to_owned(),
            daemon_boot_id: boot_id,
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        },
        notice: None,
    }
}

/// An address nothing listens on any more.
async fn gone() -> String {
    TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap().to_string()
}

fn tap() -> ForwardedRequest {
    ForwardedRequest {
        operation: "performInputAction",
        method: "POST",
        path: "/v0/input-actions".to_owned(),
        query: vec![("name".to_owned(), "c&d".to_owned())],
        body: Some(r#"{"deviceId":"ios-simulator:A"}"#.into()),
    }
}

#[tokio::test]
async fn an_answer_comes_back_as_it_is_and_the_process_starts_once() {
    let process = Process::start([Some((409, r#"{"error":1}"#)), Some((200, "{}"))]).await;
    let lifecycle = Lifecycle::new([process.host.clone()]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    assert!(!provider.is_running());

    let call = IosProviderCall { client_name: Some("Example".to_owned()), confirmed: true };
    let refused = provider.forward(tap(), &call).await.unwrap();
    assert_eq!((refused.status, &refused.body[..]), (409, &br#"{"error":1}"#[..]));
    assert_eq!(refused.header("X-Trail-Pixel-Width"), Some("1206"));
    assert!(provider.is_running());
    provider.forward(tap(), &IosProviderCall::default()).await.unwrap();

    assert_eq!(lifecycle.starts(), 1);
    let requests: Vec<String> = process.requests().iter().map(|request| request.to_lowercase()).collect();
    assert!(requests[0].starts_with("post /v0/input-actions?"), "{}", requests[0]);
    assert!(requests[0].contains("c%26d"), "{}", requests[0]);
    assert!(requests[0].contains("authorization: bearer secret"));
    assert!(requests[0].contains("x-trail-client-name: example"));
    assert!(requests[0].contains("trail-confirm: true"));
    assert!(requests[0].ends_with(r#"{"deviceid":"ios-simulator:a"}"#));
    assert!(!requests[1].contains("trail-confirm"));
}

#[tokio::test]
async fn a_process_that_is_gone_or_refuses_the_token_is_replaced_once() {
    let process = Process::start([Some((200, "{}"))]).await;
    let lifecycle = Lifecycle::new([gone().await, process.host.clone()]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    assert_eq!(provider.forward(tap(), &IosProviderCall::default()).await.unwrap().status, 200);
    assert_eq!((lifecycle.starts(), process.requests().len()), (2, 1));

    let old = Process::start([Some((401, "{}"))]).await;
    let new = Process::start([Some((401, "{}"))]).await;
    let lifecycle = Lifecycle::new([old.host.clone(), new.host.clone()]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    assert_eq!(provider.forward(tap(), &IosProviderCall::default()).await.unwrap().status, 401);
    assert_eq!((lifecycle.starts(), old.requests().len(), new.requests().len()), (2, 1, 1));

    let lifecycle = Lifecycle::new([gone().await, gone().await]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    let error = provider.forward(tap(), &IosProviderCall::default()).await.unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::HostTransportUnavailable, true));
    assert_eq!(lifecycle.starts(), 2);
}

/// The tap may have landed: a second one would be another tap.
#[tokio::test]
async fn a_request_the_process_took_is_never_sent_again() {
    let first = Process::start([None]).await;
    let second = Process::start([Some((200, "{}"))]).await;
    let lifecycle = Lifecycle::new([first.host.clone(), second.host.clone()]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());

    let error = provider.forward(tap(), &IosProviderCall::default()).await.unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::HostTransportUnavailable, false));
    assert_eq!((first.requests().len(), second.requests().len(), lifecycle.starts()), (1, 0, 1));
    assert!(!provider.is_running());

    // The next call has a process again.
    assert_eq!(provider.forward(tap(), &IosProviderCall::default()).await.unwrap().status, 200);
    assert_eq!(lifecycle.starts(), 2);
}

#[tokio::test]
async fn calls_at_once_share_one_start_and_a_failed_start_says_why() {
    let process = Process::start([Some((200, "{}")), Some((200, "{}"))]).await;
    let lifecycle = Lifecycle::new([process.host.clone()]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    let call = IosProviderCall::default();
    let (one, two) = tokio::join!(provider.forward(tap(), &call), provider.forward(tap(), &call));
    assert_eq!((one.unwrap().status, two.unwrap().status, lifecycle.starts()), (200, 200, 1));

    let provider = IosProvider::with_lifecycle(Lifecycle::new([]));
    let error = provider.forward(tap(), &call).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.causes, [TrailErrorCode::DaemonUnavailable]);
    assert!(error.details.iter().any(|detail| (detail.key.as_str(), detail.value.as_str()) == ("reason", "test_none")));
}

#[tokio::test]
async fn nothing_starts_after_the_daemon_stopped() {
    let lifecycle = Lifecycle::new([gone().await]);
    let provider = IosProvider::with_lifecycle(lifecycle.clone());
    provider.stop().await;
    let error = provider.forward(tap(), &IosProviderCall::default()).await.unwrap_err();
    assert_eq!((error.code, lifecycle.starts()), (TrailErrorCode::Cancelled, 0));
}

#[test]
fn the_provider_is_the_one_named_else_the_one_beside_the_daemon() {
    let home = tempfile::tempdir().unwrap();
    let daemon = home.path().join("traild");
    std::fs::write(&daemon, "").unwrap();
    let resolve = |named: Option<&str>| {
        IosProviderConfiguration::resolve(Path::new("/data"), &|_| named.map(str::to_owned), Some(&daemon))
    };
    assert_eq!(resolve(None), None);
    assert_eq!(resolve(Some("")), None);
    if cfg!(target_os = "macos") {
        let named = resolve(Some("/opt/traild")).unwrap();
        assert_eq!(named.executable, Path::new("/opt/traild"));
        assert_eq!(named.data_directory, Path::new("/data/ios-provider"));
        assert_eq!(named.captures, Path::new("/data/captures"));
        std::fs::write(home.path().join("traild-ios"), "").unwrap();
        assert_eq!(resolve(None).unwrap().executable, home.path().canonicalize().unwrap().join("traild-ios"));
    }
}

fn device(id: &str, name: &str) -> serde_json::Value {
    let ios = id.starts_with("ios");
    json!({
        "deviceId": id, "reference": "old", "name": name, "runtime": "Test 1",
        "platform": if ios { "ios" } else { "android" },
        "environment": if ios { "simulator" } else { "emulator" },
        "observedState": "started", "sessionReadiness": "notProbed", "observedMonotonicNanoseconds": 1,
    })
}

fn list(value: serde_json::Value) -> api::DeviceListResponse {
    let mut whole = json!({
        "diagnostics": [], "notConfigured": [], "configurationRequired": false,
        "metadata": { "correlationId": "c", "protocolVersion": { "major": 0, "minor": 5 } },
    });
    whole.as_object_mut().unwrap().extend(value.as_object().unwrap().clone());
    serde_json::from_value(whole).unwrap()
}

#[test]
fn a_merged_list_has_each_device_once_in_order_with_a_reference_of_its_own() {
    let own = list(json!({ "devices": [device("android-emulator:P", "Phone")] }));
    // The provider also sees the emulator: that row is the daemon's.
    let ios = trail_ios::ios_devices(list(json!({
        "devices": [device("android-emulator:P", "Phone"), device("ios-simulator:A", "Phone")],
        "diagnostics": [
            { "code": "a", "message": "m", "fields": [{ "key": "adapterId", "value": "ios-simulator" }] },
            { "code": "b", "message": "m", "fields": [{ "key": "adapterId", "value": "android-emulator" }] },
        ],
    })));
    let merged = trail_ios::merged_devices(own, Ok(ios)).unwrap();
    let ids: Vec<&str> = merged.devices.iter().map(|device| device.device_id.as_str()).collect();
    assert_eq!(ids, ["ios-simulator:A", "android-emulator:P"]);
    assert_ne!(merged.devices[0].reference, merged.devices[1].reference);
    assert!(merged.devices.iter().all(|device| device.reference != "old"));
    let codes: Vec<&str> = merged.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect();
    assert_eq!(codes, ["a"]);
}

#[test]
fn a_phone_is_in_use_once_the_provider_was_asked_for_it() {
    let phone = |id: &str, requested: bool| {
        let mut phone = device(id, "Test iPhone");
        phone["environment"] = json!("physical");
        phone["bootIdentity"] = json!("boot");
        phone["physicalConnection"] =
            json!({ "transports": ["usb"], "activeTransport": "usb", "hardwareModel": "iPhone18,1" });
        phone["usage"] = json!({ "state": "free", "requested": requested, "activeOperations": 1, "clients": [] });
        phone
    };
    let (idle, used) = (phone("ios-device:idle", false), phone("ios-device:used", true));
    let devices = list(json!({ "devices": [device("ios-simulator:A", "Phone"), idle, used] }));
    assert_eq!(IosInventory::descriptors(&devices).len(), 3);
    assert_eq!(IosInventory::in_use(&devices), HashSet::from([DeviceId::parse("ios-device:used").unwrap()]));
}

#[test]
fn configuration_is_required_only_when_no_platform_is_set_up() {
    let setup = |adapter: &str, platform: &str| json!({ "adapterId": adapter, "platform": platform, "reason": "xcode_not_installed" });
    let ios = |setups: Vec<serde_json::Value>| {
        trail_ios::ios_devices(list(json!({ "devices": [], "notConfigured": setups, "configurationRequired": false })))
    };
    let own = || list(json!({ "devices": [], "configurationRequired": true }));
    let neither = ios(vec![setup("ios-simulator", "ios"), setup("ios-device", "ios"), setup("android", "android")]);
    assert_eq!(neither.not_configured.as_ref().unwrap().len(), 2);
    let merged = trail_ios::merged_devices(own(), Ok(neither)).unwrap();
    assert_eq!((merged.configuration_required, merged.not_configured.unwrap().len()), (Some(true), 2));
    let one = ios(vec![setup("ios-device", "ios")]);
    assert_eq!(trail_ios::merged_devices(own(), Ok(one)).unwrap().configuration_required, Some(false));
}

#[test]
fn a_provider_without_an_answer_leaves_the_daemons_list_and_says_so() {
    let own = list(json!({ "devices": [device("android-emulator:P", "Phone")] }));
    let error = TrailError::new(TrailErrorCode::HostTransportUnavailable, "Gone.");
    let merged = trail_ios::merged_devices(own.clone(), Err(error)).unwrap();
    assert_eq!(merged.devices, own.devices);
    assert_eq!(merged.diagnostics[0].code, "adapter_discovery_failed");
}

#[test]
fn the_crashes_of_both_are_newest_first_up_to_the_limit() {
    let crash = |id: &str, device: &str, minute: u8| {
        serde_json::json!({
            "id": id, "deviceId": device, "processName": "Example", "processRole": "application", "discovery": "live",
            "kind": "signal", "completeness": "complete", "occurredAt": format!("2026-01-01T10:{minute:02}:00Z"),
            "frames": [],
        })
    };
    let crashes = |crashes: Vec<serde_json::Value>| -> api::CrashListResponse {
        let metadata = serde_json::json!({ "protocolVersion": { "major": 0, "minor": 5 }, "correlationId": "corr" });
        serde_json::from_value(serde_json::json!({ "crashes": crashes, "metadata": metadata })).unwrap()
    };
    let merged = |limit| {
        let own = crashes(vec![crash("C", "android-emulator:Pixel", 3), crash("A", "android-emulator:Pixel", 1)]);
        // What the provider's process saw of an Android device is this daemon's to say.
        let ios = crashes(vec![crash("B", "ios-simulator:ONE", 2), crash("X", "android-emulator:Pixel", 4)]);
        trail_ios::crash_list(own, ios, limit).crashes.into_iter().map(|crash| crash.id).collect::<Vec<_>>()
    };
    assert_eq!(merged(None), ["C", "B", "A"]);
    assert_eq!(merged(Some(2)), ["C", "B"]);
}

#[test]
fn the_topics_are_the_contracts() {
    let contract = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Contracts/websocket.yaml");
    let text = std::fs::read_to_string(contract).unwrap();
    let documents = yaml_rust2::YamlLoader::load_from_str(&text).unwrap();
    let topics = &documents[0]["x-trail-topics"];
    let described: Vec<(String, bool, bool)> = topics
        .as_vec()
        .expect("a list of topics")
        .iter()
        .map(|topic| {
            let field = |name: &str| topic[name].as_str().unwrap().to_owned();
            (field("name"), field("class") == "flow", field("scope") == "device")
        })
        .collect();
    let ours: Vec<_> = TOPICS.iter().map(|topic| (topic.name.to_owned(), topic.is_flow, topic.is_device)).collect();
    assert_eq!(ours, described);
}
