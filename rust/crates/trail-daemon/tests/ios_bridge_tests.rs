//! A daemon with an emulator of its own and an iOS provider beside it. The provider is a second
//! daemon of this process, over real sockets, that sees one simulator and the same emulator.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::Message;
use trail_api::ProtocolVersion;
use trail_base::{
    ContinuousRuntimeClock, DeviceId, DeviceNamespace, OwnedTask, TrailError, TrailErrorCode, TrailResult,
};
use trail_client::lifecycle::{DaemonRegistry, LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::wire::{DaemonEndpoint, connect_socket};
use trail_client::{DaemonStatus, TrailClientError, TrailClientResult};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::ios::IosDevices;
use trail_daemon::observations::{ObservationClientIdentity, ObservationEmitter, ObservationKey};
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions};
use trail_daemon::wire::ObservationFailure;
use trail_daemon_application::DaemonApplicationConfiguration;
use trail_daemon_operations::{OperationBody, OperationFailure, OperationRequest};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_ios::IosProvider;
use trail_logging::{Area, Logger};
use trail_session::testing::FakeSessionAdapter;

const SIMULATOR: &str = "ios-simulator:SIM-1";
const EMULATOR: &str = "android-emulator:EMU-1";

fn device(namespace: DeviceNamespace, native_id: &str, name: &str) -> DeviceDescriptor {
    let device_id = DeviceId::new(namespace, native_id).unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, name, "Test 1", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native_id}"));
    DeviceDescriptor::new(init).unwrap()
}

fn emulator() -> Arc<FakeSessionAdapter> {
    let devices = vec![device(DeviceNamespace::AndroidEmulator, "EMU-1", "Pixel")];
    let namespace = DeviceNamespace::AndroidEmulator;
    Arc::new(FakeSessionAdapter::with_fixtures("android-emulator", namespace, devices, None, None, None))
}

fn simulator() -> Arc<FakeSessionAdapter> {
    let devices = vec![device(DeviceNamespace::IosSimulator, "SIM-1", "iPhone")];
    let namespace = DeviceNamespace::IosSimulator;
    Arc::new(FakeSessionAdapter::with_fixtures("ios-simulator", namespace, devices, None, None, None))
}

async fn composed(
    boot_id: &str,
    home: &tempfile::TempDir,
    adapters: Vec<Arc<FakeSessionAdapter>>,
    ios: Option<IosDevices>,
) -> DaemonComposition {
    let adapters = adapters.into_iter().map(|adapter| adapter as _).collect();
    let mut runtime = DaemonRuntimeServiceConfiguration::new(boot_id, adapters);
    runtime.foreign_devices = ios.as_ref().map(IosDevices::selectable);
    let runtime = DaemonRuntimeService::new(runtime).unwrap();
    let configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    DaemonComposition::assemble_with_ios(configuration, ios, Vec::new()).await
}

/// The daemon of `composition` on a port of its own.
async fn listen(composition: DaemonComposition, boot_id: &str) -> (DaemonEndpoint, JoinHandle<TrailResult<()>>) {
    let token = DaemonBearerToken::generate().unwrap();
    let (listening, port) = oneshot::channel();
    let options = DaemonHostTransportOptions {
        application: composition.application.clone(),
        operations: composition.operations.clone(),
        observation_channel: composition.observation_channel.clone(),
        token: token.clone(),
        port: 0,
        maximum_web_socket_message_bytes: DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES,
        logger: Logger::new(Area::Daemon, "transport"),
        clock: ContinuousRuntimeClock::shared(),
        termination_requests: None,
        on_listening: Box::new(move |port| {
            listening.send(port).unwrap();
            Box::pin(std::future::ready(Ok(())))
        }),
        on_shutdown_requested: Box::new(move || {
            Box::pin(async move {
                drop(composition);
            })
        }),
    };
    let running = tokio::spawn(DaemonHostTransport::run(options));
    let host = format!("127.0.0.1:{}", port.await.unwrap());
    let endpoint = DaemonEndpoint {
        base_url: format!("http://{host}"),
        canonical_host: host,
        bearer_token: token.raw_value().to_owned(),
        daemon_boot_id: boot_id.to_owned(),
        process_id: 1,
        protocol_version: ProtocolVersion::CURRENT,
        client_name: None,
    };
    (endpoint, running)
}

/// The provider's process: started by the first call that needs it.
struct Provider {
    home: tempfile::TempDir,
    adapter: Arc<FakeSessionAdapter>,
    starts: AtomicUsize,
    refuses: bool,
    running: Mutex<Option<JoinHandle<TrailResult<()>>>>,
}

#[async_trait]
impl TrailClientDaemonLifecycle for Provider {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Stopped
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        self.starts.fetch_add(1, Ordering::SeqCst);
        if self.refuses {
            return Err(TrailClientError::from(TrailError::new(
                TrailErrorCode::DaemonUnavailable,
                "It does not start.",
            )));
        }
        let composition = composed("provider-boot", &self.home, vec![self.adapter.clone(), emulator()], None).await;
        let (endpoint, running) = listen(composition, "provider-boot").await;
        *self.running.lock().unwrap() = Some(running);
        let host = endpoint.canonical_host.clone();
        Ok(LoadedDaemonState {
            registry: DaemonRegistry {
                schema_version: 1,
                protocol_version: ProtocolVersion::CURRENT,
                pid: 1,
                process_start_identity: "start".to_owned(),
                daemon_boot_id: "provider-boot".to_owned(),
                base_url: format!("http://{host}"),
                canonical_host: host.clone(),
                token_relative_path: "token".to_owned(),
                created_at: time::OffsetDateTime::UNIX_EPOCH,
                ready_at: time::OffsetDateTime::UNIX_EPOCH,
                build_identity: None,
                product_version: None,
                executable: None,
            },
            endpoint,
            notice: None,
        })
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        Ok(None)
    }
}

struct Daemon {
    composition: DaemonComposition,
    provider: Arc<Provider>,
    _home: tempfile::TempDir,
}

impl Daemon {
    async fn start() -> Self {
        Self::with_provider(false).await
    }

    async fn with_provider(refuses: bool) -> Self {
        let provider = Arc::new(Provider {
            home: tempfile::tempdir().unwrap(),
            adapter: simulator(),
            starts: AtomicUsize::new(0),
            refuses,
            running: Mutex::default(),
        });
        let home = tempfile::tempdir().unwrap();
        let ios = IosDevices::new(IosProvider::with_lifecycle(provider.clone()));
        Self { composition: composed("own-boot", &home, vec![emulator()], Some(ios)).await, provider, _home: home }
    }

    fn starts(&self) -> usize {
        self.provider.starts.load(Ordering::SeqCst)
    }

    /// The answer's status and JSON; an error of this process as its code.
    async fn call(&self, operation: &str, body: Value) -> Result<(u16, Value), TrailErrorCode> {
        let request = OperationRequest {
            path: Default::default(),
            query: Default::default(),
            body: if body.is_null() { Vec::new() } else { body.to_string().into_bytes() },
            correlation_id: "corr-test".to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: Some("Example".to_owned()),
            through_remote: false,
        };
        match self.composition.operations.serve(operation, request).unwrap().await {
            Ok(reply) => match reply.body {
                OperationBody::Json(body) => Ok((reply.status, body)),
                OperationBody::Bytes { data, .. } => Ok((reply.status, serde_json::from_slice(&data).unwrap())),
                OperationBody::Empty => Ok((reply.status, Value::Null)),
            },
            Err(OperationFailure::Trail(error)) => Err(error.code),
            Err(failure) => panic!("{operation}: {failure:?}"),
        }
    }

    async fn probe(&self, selector: &str) -> Value {
        let body = json!({ "deviceId": selector, "clientKind": "test", "clientInstanceId": "client-1" });
        let (status, answer) = self.call("probeSession", body).await.unwrap();
        assert_eq!(status, 200, "{answer}");
        answer
    }

    /// The values of a topic, as its feed sends them, and how the feed ended.
    async fn observe(&self, topic: &str, device_id: Option<&str>) -> Observed {
        let descriptor = self.composition.observation_channel.registry.descriptor(topic).unwrap();
        let key = ObservationKey::new(topic, device_id.map(|id| DeviceId::parse(id).unwrap()), BTreeMap::new());
        let client = ObservationClientIdentity { kind: "test".to_owned(), instance_id: "client-1".to_owned() };
        let feed = (descriptor.make_feed)(key, client).await;
        let (sender, values) = mpsc::unbounded_channel();
        let (ended, end) = oneshot::channel();
        let task = OwnedTask::spawn(async move {
            let ending = match feed {
                Ok(feed) => {
                    let emitter = ObservationEmitter::new(move |body| {
                        let _ = sender.send(serde_json::from_slice(&body).unwrap());
                        Box::pin(std::future::ready(()))
                    });
                    feed.run(emitter).await
                }
                Err(failure) => Err(failure),
            };
            let _ = ended.send(ending);
        });
        Observed { values, end, _task: task }
    }
}

struct Observed {
    values: mpsc::UnboundedReceiver<Value>,
    end: oneshot::Receiver<Result<(), ObservationFailure>>,
    _task: OwnedTask<()>,
}

impl Observed {
    async fn next(&mut self) -> Value {
        tokio::time::timeout(Duration::from_secs(10), self.values.recv()).await.expect("no value").expect("it ended")
    }

    async fn until(&mut self, matches: impl Fn(&Value) -> bool) -> Value {
        loop {
            let value = self.next().await;
            if matches(&value) {
                return value;
            }
        }
    }
}

fn ids<'a>(list: &'a Value, items: &str) -> Vec<&'a str> {
    list[items].as_array().unwrap().iter().map(|item| item["deviceId"].as_str().unwrap()).collect()
}

#[tokio::test]
async fn every_device_is_listed_once_whoever_drives_it() {
    let daemon = Daemon::start().await;
    let (status, list) = daemon.call("listDevices", Value::Null).await.unwrap();
    assert_eq!((status, ids(&list, "devices")), (200, vec![SIMULATOR, EMULATOR]));
    assert_eq!(list["metadata"]["correlationId"], "corr-test");
    daemon.call("listDevices", Value::Null).await.unwrap();
    assert_eq!(daemon.starts(), 1);
}

#[tokio::test]
async fn an_ios_device_answers_by_id_and_by_name_and_the_emulator_stays_here() {
    let daemon = Daemon::start().await;
    // Nothing iOS was asked: the provider does not start for an emulator's id.
    assert_eq!(daemon.probe(EMULATOR).await["session"]["daemonBootId"], "own-boot");
    assert_eq!(daemon.starts(), 0);

    assert_eq!(daemon.probe(SIMULATOR).await["session"]["daemonBootId"], "provider-boot");
    let by_name = daemon.probe("iPhone").await;
    assert_eq!(by_name["session"]["deviceId"], SIMULATOR);
    assert_eq!(by_name["session"]["daemonBootId"], "provider-boot");
    assert_eq!(daemon.probe("Pixel").await["session"]["daemonBootId"], "own-boot");

    let (_, sessions) = daemon.call("listSessions", Value::Null).await.unwrap();
    assert_eq!(ids(&sessions, "sessions"), [EMULATOR, SIMULATOR]);
    assert_eq!(daemon.starts(), 1);
}

#[tokio::test]
async fn the_providers_refusal_goes_out_as_it_came() {
    let daemon = Daemon::start().await;
    let body = json!({ "deviceId": "ios-simulator:GONE", "clientKind": "test", "clientInstanceId": "client-1" });
    let (status, answer) = daemon.call("probeSession", body).await.unwrap();
    assert_eq!((status, &answer["error"]["code"]), (404, &json!("device_not_found")));
    let nobody = json!({ "deviceId": "Nobody", "clientKind": "test", "clientInstanceId": "client-1" });
    assert_eq!(daemon.call("probeSession", nobody).await, Err(TrailErrorCode::DeviceNotFound));
}

#[tokio::test]
async fn what_only_reads_the_daemon_never_starts_the_provider() {
    let daemon = Daemon::start().await;
    let adapters = |health: &Value| -> Vec<String> {
        let adapters = health["adapters"].as_array().unwrap().iter();
        adapters.map(|adapter| adapter["adapterId"].as_str().unwrap().to_owned()).collect()
    };
    let (_, health) = daemon.call("getHealth", Value::Null).await.unwrap();
    assert_eq!(adapters(&health), ["android-emulator"]);
    daemon.call("listSessions", Value::Null).await.unwrap();
    let missing = daemon.call("readActionBatch", json!({ "batchId": "0f9a1c7e-3b5d-4e2a-9c8b-7d6e5f4a3b2c" })).await;
    assert!(missing.is_err(), "{missing:?}");
    assert_eq!(daemon.starts(), 0);

    daemon.probe(SIMULATOR).await;
    let (_, health) = daemon.call("getHealth", Value::Null).await.unwrap();
    assert_eq!(adapters(&health), ["android-emulator", "ios-simulator"]);
    assert_eq!(health["daemonBootId"], "own-boot");
}

#[tokio::test]
async fn a_setting_for_every_device_reaches_a_provider_that_is_up() {
    let daemon = Daemon::start().await;
    let file = daemon.provider.home.path().join("capture-settings.json");
    daemon.call("changeCaptureSettings", json!({ "recordsDeviceSound": true })).await.unwrap();
    assert!(!file.exists());
    assert_eq!(daemon.starts(), 0, "a setting alone starts nothing");

    daemon.probe(SIMULATOR).await;
    let (_, settings) = daemon.call("changeCaptureSettings", json!({ "soundReminderSuppressed": true })).await.unwrap();
    assert_eq!(settings["recordsDeviceSound"], true, "the answer is this daemon's");
    let shared: Value = serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap();
    assert_eq!(shared["soundReminderSuppressed"], true);
}

#[tokio::test]
async fn a_provider_that_does_not_start_leaves_the_emulator_working() {
    let daemon = Daemon::with_provider(true).await;
    let (status, list) = daemon.call("listDevices", Value::Null).await.unwrap();
    assert_eq!((status, ids(&list, "devices")), (200, vec![EMULATOR]));
    assert_eq!(list["diagnostics"][0]["code"], "adapter_discovery_failed");
    daemon.probe("Pixel").await;
    let body = json!({ "deviceId": SIMULATOR, "clientKind": "test", "clientInstanceId": "client-1" });
    assert_eq!(daemon.call("probeSession", body).await, Err(TrailErrorCode::HostTransportUnavailable));

    let first = daemon.observe("devices", None).await.next().await;
    assert_eq!(ids(&first, "devices"), [EMULATOR]);
}

#[tokio::test]
async fn the_devices_topic_starts_whole_and_follows_the_provider() {
    let daemon = Daemon::start().await;
    let mut devices = daemon.observe("devices", None).await;
    assert_eq!(ids(&devices.next().await, "devices"), [SIMULATOR, EMULATOR]);

    let mut simulators = vec![device(DeviceNamespace::IosSimulator, "SIM-1", "iPhone")];
    simulators.push(device(DeviceNamespace::IosSimulator, "SIM-2", "iPad"));
    daemon.provider.adapter.set_devices(simulators);
    // A Session's phases are among what makes a daemon read its catalog again.
    daemon.probe(SIMULATOR).await;
    let changed = devices.until(|list| list["devices"].as_array().unwrap().len() == 3).await;
    assert_eq!(ids(&changed, "devices").last(), Some(&EMULATOR));
}

#[tokio::test]
async fn the_sessions_topic_has_the_sessions_of_both() {
    let daemon = Daemon::start().await;
    let mut sessions = daemon.observe("sessions", None).await;
    assert_eq!(sessions.next().await, json!({ "snapshots": [] }));
    daemon.probe(SIMULATOR).await;
    daemon.probe(EMULATOR).await;
    let both = sessions.until(|value| value["snapshots"].as_array().unwrap().len() == 2).await;
    assert_eq!(ids(&both, "snapshots"), [EMULATOR, SIMULATOR]);
}

#[tokio::test]
async fn a_device_topic_comes_from_whoever_drives_the_device() {
    let daemon = Daemon::start().await;
    let mut own = daemon.observe("deviceDrivers", Some(EMULATOR)).await;
    own.next().await;
    assert_eq!(daemon.starts(), 0);
    let mut relayed = daemon.observe("deviceDrivers", Some(SIMULATOR)).await;
    relayed.next().await;
    assert_eq!(daemon.starts(), 1);
}

/// `simulatorServices` exists for an iOS device alone, and this process has no source for it.
#[tokio::test]
async fn a_topic_this_process_has_no_source_for_is_refused_for_the_emulator() {
    let daemon = Daemon::start().await;
    let observed = daemon.observe("simulatorServices", Some(EMULATOR)).await;
    let ended = tokio::time::timeout(Duration::from_secs(10), observed.end).await.unwrap().unwrap();
    let Err(ObservationFailure::Trail(error)) = ended else { panic!("{ended:?}") };
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(daemon.starts(), 0);
}

#[tokio::test]
async fn the_provider_stops_with_the_daemon() {
    let daemon = Daemon::start().await;
    daemon.probe(SIMULATOR).await;
    daemon.composition.application.begin_shutdown().await;
    let provider = daemon.provider.running.lock().unwrap().take().unwrap();
    tokio::time::timeout(Duration::from_secs(10), provider).await.expect("the provider still runs").unwrap().unwrap();
}

/// A Session held over the daemon's own socket, by whichever process drives the device.
#[tokio::test]
async fn a_session_is_held_through_this_daemon_whoever_drives_the_device() {
    let daemon = Daemon::start().await;
    let provider = daemon.provider.clone();
    let (endpoint, _running) = listen(daemon.composition, "own-boot").await;
    for (selector, device_id, boot_id, starts) in
        [("Pixel", EMULATOR, "own-boot", 1), ("iPhone", SIMULATOR, "provider-boot", 1)]
    {
        let mut socket = connect_socket(&endpoint, "/v0/session-holds", 1 << 20).await.unwrap();
        let version = json!({ "major": 0, "minor": 5 });
        let acquire = json!({
            "version": version, "type": "session.acquire", "requestId": "r1",
            "deviceId": selector, "clientKind": "test", "clientInstanceId": "client-1",
        });
        socket.send(Message::text(acquire.to_string())).await.unwrap();
        let answer = socket.next().await.unwrap().unwrap().into_text().unwrap();
        let answer: Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["type"], "session.acquired", "{answer}");
        assert_eq!(answer["session"]["deviceId"], device_id);
        assert_eq!(answer["session"]["daemonBootId"], boot_id);
        let release = json!({
            "version": version, "type": "session.release", "requestId": "r2",
            "sessionId": answer["session"]["sessionId"],
        });
        socket.send(Message::text(release.to_string())).await.unwrap();
        let answer = socket.next().await.unwrap().unwrap().into_text().unwrap();
        assert!(answer.contains("session.released"), "{answer}");
        assert!(matches!(socket.next().await, Some(Ok(Message::Close(_)))));
        assert_eq!(provider.starts.load(Ordering::SeqCst), starts);
    }
}
