//! The topics of `/v0/observations` over a daemon with one fake device: what each sends first, what
//! it sends again, and the contract's list of them.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use trail_base::{Buffering, DeviceId, DeviceNamespace, EventStream, OwnedTask, TrailErrorCode, event_stream};
use trail_daemon::observations::{
    ObservationClientIdentity, ObservationEmitter, ObservationKey, ObservationTopicRegistry,
};
use trail_daemon::wire::ObservationFailure;
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use yaml_rust2::{Yaml, YamlLoader};

struct Daemon {
    device_id: DeviceId,
    application: Arc<DaemonApplication>,
    registry: ObservationTopicRegistry,
    _directory: tempfile::TempDir,
}

impl Daemon {
    fn new() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "topic-device").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Topic iPhone", "iOS Test", DeviceObservedState::Started, 1);
        device.boot_identity = Some("topic-boot".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(device).unwrap()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-topic-boot", vec![adapter]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            DaemonRuntimeService::new(configuration).unwrap(),
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        let registry = ObservationTopicRegistry::standard(&application);
        Self { device_id, application, registry, _directory: directory }
    }

    fn global(&self, topic: &str) -> ObservationKey {
        ObservationKey::topic(topic)
    }

    fn of_device(&self, topic: &str) -> ObservationKey {
        ObservationKey::new(topic, Some(self.device_id.clone()), BTreeMap::new())
    }

    async fn subscribe(&self, key: ObservationKey) -> Result<Subscription, ObservationFailure> {
        let descriptor = self.registry.descriptor(&key.topic).expect("the topic is registered");
        let client = ObservationClientIdentity { kind: "test".to_owned(), instance_id: "topics".to_owned() };
        let feed = (descriptor.make_feed)(key, client).await?;
        let (sender, bodies) = event_stream(Buffering::Unbounded);
        let running = OwnedTask::spawn(async move {
            let emitter = ObservationEmitter::new(move |body| {
                sender.send(body);
                Box::pin(async {})
            });
            feed.run(emitter).await.unwrap_or_else(|error| panic!("the feed ended: {error:?}"));
        });
        Ok(Subscription { bodies, _running: running })
    }

    async fn refusal(&self, key: ObservationKey) -> (TrailErrorCode, String, Option<String>) {
        match self.subscribe(key).await {
            Err(ObservationFailure::Trail(error)) => {
                let field =
                    error.details.iter().find(|detail| detail.key == "field").map(|detail| detail.value.clone());
                (error.code, error.message, field)
            }
            Err(other) => panic!("another failure: {other:?}"),
            Ok(_) => panic!("the topic opened"),
        }
    }
}

struct Subscription {
    bodies: EventStream<Vec<u8>>,
    _running: OwnedTask<()>,
}

impl Subscription {
    async fn next(&mut self) -> Value {
        let body = tokio::time::timeout(Duration::from_secs(10), self.bodies.next())
            .await
            .expect("a value arrives")
            .expect("the feed is alive");
        serde_json::from_slice(&body).unwrap()
    }

    /// The first value that satisfies `wanted`: a change can pass through others.
    async fn next_where(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
        loop {
            let value = self.next().await;
            if wanted(&value) {
                return value;
            }
        }
    }

    async fn assert_quiet(&mut self, during: Duration) {
        if let Ok(value) = tokio::time::timeout(during, self.bodies.next()).await {
            panic!("a value nobody expected: {value:?}");
        }
    }
}

fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Cli, "topic-client", "session.hold", "topic-correlation", None).unwrap()
}

// MARK: The contract

fn contract_topics() -> BTreeMap<String, (String, String)> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Contracts/websocket.yaml");
    let documents = YamlLoader::load_from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let topics = documents[0]["x-trail-topics"].as_vec().expect("the contract lists the topics");
    let text = |topic: &Yaml, field: &str| topic[field].as_str().unwrap().to_owned();
    let listed: BTreeMap<_, _> =
        topics.iter().map(|topic| (text(topic, "name"), (text(topic, "class"), text(topic, "scope")))).collect();
    assert_eq!(listed.len(), topics.len(), "the contract lists a topic twice");
    listed
}

fn registered_topics(registry: &ObservationTopicRegistry) -> BTreeMap<String, (String, String)> {
    let topics = registry.all();
    let registered: BTreeMap<_, _> = topics
        .iter()
        .map(|topic| (topic.name.clone(), (topic.topic_class.as_str().to_owned(), topic.scope.as_str().to_owned())))
        .collect();
    assert_eq!(registered.len(), topics.len(), "the registry has a topic twice");
    registered
}

#[tokio::test]
async fn every_registered_topic_is_the_contracts_with_its_class_and_scope() {
    let contract = contract_topics();
    for (name, registered) in registered_topics(&Daemon::new().registry) {
        assert_eq!(Some(&registered), contract.get(&name), "{name}");
    }
}

#[tokio::test]
#[ignore = "the topics whose sources are not ported yet are missing"]
async fn the_registry_and_the_contract_are_one_set_of_topics() {
    assert_eq!(registered_topics(&Daemon::new().registry), contract_topics());
}

// MARK: Devices and Sessions

#[tokio::test]
async fn devices_sends_the_catalog_and_again_when_a_client_starts_or_stops_using_one() {
    let daemon = Daemon::new();
    let mut devices = daemon.subscribe(daemon.global("devices")).await.unwrap();
    let first = devices.next().await;
    assert_eq!(first["devices"][0]["deviceId"], daemon.device_id.as_str());
    assert_eq!(first["metadata"]["correlationId"], "observation");

    let hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let client = |value: &Value| value["devices"][0]["usage"]["clients"][0].clone();
    let held = devices.next_where(|value| client(value)["active"] == true).await;
    assert_eq!(client(&held)["kind"], "cli");
    assert_eq!(client(&held)["instanceId"], "topic-client");

    hold.close(trail_daemon_services::SessionHoldReleaseReason::ClientRequest).await;
    // The client that left stays listed for its grace, no longer active.
    let released = devices.next_where(|value| client(value)["active"] == false).await;
    assert_eq!(client(&released)["instanceId"], "topic-client");
}

#[tokio::test]
async fn sessions_sends_none_and_then_the_one_a_client_opened() {
    let daemon = Daemon::new();
    let mut sessions = daemon.subscribe(daemon.global("sessions")).await.unwrap();
    assert_eq!(sessions.next().await, json!({ "snapshots": [] }));

    let _hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let ready = sessions.next_where(|value| value["snapshots"][0]["state"] == "ready").await;
    assert_eq!(ready["snapshots"][0]["deviceId"], daemon.device_id.as_str());
}

#[tokio::test]
async fn device_drivers_sends_who_uses_the_device_and_takes_no_parameters() {
    let daemon = Daemon::new();
    let mut drivers = daemon.subscribe(daemon.of_device("deviceDrivers")).await.unwrap();
    assert_eq!(drivers.next().await["drivers"], json!([]));
    let _hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let used = drivers.next_where(|value| value["drivers"].as_array().is_some_and(|all| !all.is_empty())).await;
    assert_eq!(used["deviceId"], daemon.device_id.as_str());

    assert_eq!(
        daemon.refusal(daemon.global("deviceDrivers")).await,
        (
            TrailErrorCode::InvalidArgument,
            "The deviceDrivers topic needs a device.".to_owned(),
            Some("deviceId".to_owned())
        )
    );
    let mut key = daemon.of_device("deviceDrivers");
    key.parameters.insert("limit".to_owned(), "1".to_owned());
    assert_eq!(
        daemon.refusal(key).await,
        (
            TrailErrorCode::InvalidArgument,
            "The deviceDrivers topic does not take parameters.".to_owned(),
            Some("params.limit".to_owned())
        )
    );
}

// MARK: Settings

#[tokio::test]
async fn the_daemons_settings_are_sent_and_again_only_when_they_change() {
    let daemon = Daemon::new();
    let mut quit = daemon.subscribe(daemon.global("quitSettings")).await.unwrap();
    let mut captures = daemon.subscribe(daemon.global("captureSettings")).await.unwrap();
    let mut toolsets = daemon.subscribe(daemon.global("toolsets")).await.unwrap();
    let first = quit.next().await;
    let first_captures = captures.next().await;
    let first_toolsets = toolsets.next().await;
    assert_eq!(first["metadata"]["correlationId"], "observation");
    assert_eq!(first_captures["metadata"]["correlationId"], "observation");
    assert_eq!(first_toolsets["metadata"]["correlationId"], "observation");

    let settings = daemon.application.quit_settings();
    let kept = settings.settings().keep_in_menu_bar;
    settings.change(Some(kept), None).unwrap();
    quit.assert_quiet(Duration::from_millis(100)).await;
    settings.change(Some(!kept), None).unwrap();
    assert_eq!(first["keepInMenuBar"], json!(kept));
    assert_eq!(quit.next().await["keepInMenuBar"], json!(!kept));
    captures.assert_quiet(Duration::from_millis(50)).await;
    toolsets.assert_quiet(Duration::from_millis(50)).await;
}

#[tokio::test]
async fn physical_device_preferences_are_sent_and_again_when_one_changes() {
    let daemon = Daemon::new();
    let mut preferences = daemon.subscribe(daemon.global("physicalDevicePreferences")).await.unwrap();
    let first = preferences.next().await;
    let before = first["turnOnWirelessWhenPlugged"].as_bool().unwrap();
    daemon.application.physical_device_preferences().set(!before).await.unwrap();
    let changed = preferences.next_where(|value| value["turnOnWirelessWhenPlugged"] != json!(before)).await;
    assert_eq!(changed["turnOnWirelessWhenPlugged"], json!(!before));
}

#[tokio::test]
async fn deep_links_sends_one_applications_links_and_takes_exactly_that_application() {
    let daemon = Daemon::new();
    let key = |parameters: &[(&str, &str)]| {
        let parameters = parameters
            .iter()
            .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
            .collect::<BTreeMap<_, _>>();
        ObservationKey::new("deepLinks", None, parameters)
    };
    let refused = (
        TrailErrorCode::InvalidArgument,
        "The deepLinks topic takes exactly one parameter, applicationId.".to_owned(),
        Some("applicationId".to_owned()),
    );
    for wrong in [&[][..], &[("applicationId", "")], &[("applicationId", "com.example.app"), ("limit", "1")]] {
        assert_eq!(daemon.refusal(key(wrong)).await, refused);
    }

    let mut links = daemon.subscribe(key(&[("applicationId", "com.example.app")])).await.unwrap();
    assert_eq!(links.next().await["links"], json!([]));
    daemon.application.save_deep_link("com.example.app", Some("Home"), "exampleapp://home").unwrap();
    let saved = links.next().await;
    assert_eq!(saved["links"][0]["url"], "exampleapp://home");
}

// MARK: The host

#[tokio::test]
async fn a_host_without_the_android_tools_still_sends_a_first_value_of_each_topic() {
    let daemon = Daemon::new();
    for (topic, expected) in [
        ("adbLocalNetworkBlocked", json!(false)),
        ("adbServerRestartOffered", json!(false)),
        ("deviceArt", json!({ "profiles": [] })),
    ] {
        let mut subscription = daemon.subscribe(daemon.global(topic)).await.unwrap();
        assert_eq!(subscription.next().await, expected, "{topic}");
    }
    let mut pairings = daemon.subscribe(daemon.global("devicePairings")).await.unwrap();
    assert_eq!(pairings.next().await["pairings"], json!([]));
    let mut readiness = daemon.subscribe(daemon.global("hostReadiness")).await.unwrap();
    assert_eq!(readiness.next().await["metadata"]["correlationId"], "observation");
}
