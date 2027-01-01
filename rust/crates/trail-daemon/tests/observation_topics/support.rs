//! A daemon with one fake device, subscribed to one topic at a time.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;
use trail_base::{Buffering, DeviceId, DeviceNamespace, EventStream, OwnedTask, TrailErrorCode, event_stream};
use trail_daemon::observations::{
    ObservationClientIdentity, ObservationEmitter, ObservationKey, ObservationTopicRegistry,
};
use trail_daemon::wire::ObservationFailure;
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
    PlatformSetupProvider,
};
use trail_remote::{RemoteAccessService, RemoteAccessServiceOptions};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeFoldFixture, FakeIdGenerator, FakeOutputFixture, FakeSessionAdapter};
use trail_tools::{MicrophoneProvider, ToolProvider};

pub struct Daemon {
    pub device_id: DeviceId,
    pub adapter: Arc<FakeSessionAdapter>,
    pub application: Arc<DaemonApplication>,
    pub registry: ObservationTopicRegistry,
    _directory: tempfile::TempDir,
}

impl Daemon {
    pub fn new() -> Self {
        Self::with(None, None)
    }

    /// Keep pairing local to the fixture, without a network listener or name lookup.
    pub fn with_remote_access() -> (Self, Arc<RemoteAccessService>) {
        let mut daemon = Self::new();
        let mut options = RemoteAccessServiceOptions::new(daemon._directory.path().join("remote"), None);
        options.name_resolver = Arc::new(|_, _| Box::pin(async { None }));
        let service = Arc::new(RemoteAccessService::new(options));
        daemon.registry = daemon.registry.with_remote_access(&service);
        (daemon, service)
    }

    /// A device whose Session can read its screen, turn it and fold it.
    pub fn with(output: Option<FakeOutputFixture>, fold: Option<Arc<FakeFoldFixture>>) -> Self {
        Self::build(output, fold, Vec::new())
    }

    /// A device whose Session answers through `tools`.
    pub fn with_tools(tools: Arc<dyn ToolProvider>) -> Self {
        Self::build(None, None, vec![tools])
    }

    /// A daemon that sets platforms up through `provider`.
    pub fn with_platform_setup(provider: Arc<dyn PlatformSetupProvider>) -> Self {
        Self::build_adjusted(None, None, Vec::new(), |configuration| {
            configuration.platform_setup_providers = vec![provider];
        })
    }

    /// A daemon with a simulated microphone.
    pub fn with_microphone(provider: Arc<dyn MicrophoneProvider>) -> Self {
        Self::build_adjusted(None, None, Vec::new(), |configuration| {
            configuration.microphone_provider = Some(provider);
        })
    }

    /// A daemon with a physical iPhone nobody uses.
    pub fn with_phone() -> Self {
        let id = DeviceId::new(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70").unwrap();
        let mut phone = DeviceDescriptorInit::new(id, "Topic phone", "iOS Test", DeviceObservedState::Started, 1);
        phone.boot_identity = Some("topic-boot".to_owned());
        phone.physical_connection = Some(
            PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None)
                .unwrap(),
        );
        Self::over("fake-ios-device", phone, None, None, Vec::new(), |_| {})
    }

    fn build(
        output: Option<FakeOutputFixture>,
        fold: Option<Arc<FakeFoldFixture>>,
        tools: Vec<Arc<dyn ToolProvider>>,
    ) -> Self {
        Self::build_adjusted(output, fold, tools, |_| {})
    }

    fn build_adjusted(
        output: Option<FakeOutputFixture>,
        fold: Option<Arc<FakeFoldFixture>>,
        tools: Vec<Arc<dyn ToolProvider>>,
        adjust: impl FnOnce(&mut DaemonApplicationConfiguration),
    ) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "topic-device").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id, "Topic iPhone", "iOS Test", DeviceObservedState::Started, 1);
        device.boot_identity = Some("topic-boot".to_owned());
        Self::over("fake-ios-simulator", device, output, fold, tools, adjust)
    }

    fn over(
        adapter_id: &str,
        device: DeviceDescriptorInit,
        output: Option<FakeOutputFixture>,
        fold: Option<Arc<FakeFoldFixture>>,
        tools: Vec<Arc<dyn ToolProvider>>,
        adjust: impl FnOnce(&mut DaemonApplicationConfiguration),
    ) -> Self {
        let device_id = device.device_id.clone();
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            adapter_id,
            device_id.namespace(),
            vec![DeviceDescriptor::new(device).unwrap()],
            output,
            None,
            fold,
        ));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-topic-boot", vec![adapter.clone()]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.tool_providers = tools;
        let directory = tempfile::tempdir().unwrap();
        let mut configuration = DaemonApplicationConfiguration::new(
            DaemonRuntimeService::new(configuration).unwrap(),
            directory.path().join("data"),
            directory.path().join("cache"),
        );
        adjust(&mut configuration);
        let application = DaemonApplication::new(configuration);
        let registry = ObservationTopicRegistry::standard(&application);
        Self { device_id, adapter, application, registry, _directory: directory }
    }

    pub fn global(&self, topic: &str) -> ObservationKey {
        ObservationKey::topic(topic)
    }

    pub fn global_with(&self, topic: &str, parameters: &[(&str, &str)]) -> ObservationKey {
        let parameters: BTreeMap<_, _> =
            parameters.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect();
        ObservationKey::new(topic, None, parameters)
    }

    pub fn of_device(&self, topic: &str) -> ObservationKey {
        self.of_device_with(topic, &[])
    }

    pub fn of_device_with(&self, topic: &str, parameters: &[(&str, &str)]) -> ObservationKey {
        let parameters: BTreeMap<_, _> =
            parameters.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect();
        ObservationKey::new(topic, Some(self.device_id.clone()), parameters)
    }

    pub async fn subscribe(&self, key: ObservationKey) -> Result<Subscription, ObservationFailure> {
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

    pub async fn refusal(&self, key: ObservationKey) -> (TrailErrorCode, String, Option<String>) {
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

pub struct Subscription {
    bodies: EventStream<Vec<u8>>,
    _running: OwnedTask<()>,
}

impl Subscription {
    pub async fn next(&mut self) -> Value {
        let body = tokio::time::timeout(Duration::from_secs(60), self.bodies.next())
            .await
            .expect("a value arrives")
            .expect("the feed is alive");
        serde_json::from_slice(&body).unwrap()
    }

    /// The first value that satisfies `wanted`: a change can pass through others.
    pub async fn next_where(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
        loop {
            let value = self.next().await;
            if wanted(&value) {
                return value;
            }
        }
    }

    pub async fn assert_quiet(&mut self, during: Duration) {
        if let Ok(value) = tokio::time::timeout(during, self.bodies.next()).await {
            panic!("a value nobody expected: {value:?}");
        }
    }
}

pub fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Cli, "topic-client", "session.hold", "topic-correlation", None).unwrap()
}
